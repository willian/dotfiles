require "minitest/autorun"
require "tmpdir"
require_relative "run"

class WorkflowTest < Minitest::Test
  SHA = "a" * 40
  BASE = "c" * 40
  SESSION = "b" * 32
  ID = "f" * 32
  TARGET = {"repo" => "owner/project", "remote" => "origin", "base" => "main"}

  def setup
    @run = Workflow.new
    @root = File.realpath(Dir.mktmpdir)
    @folder = File.join(@root, ID)
    Dir.mkdir(@folder, 0700)
    @state = @run.profile(name: "claude").merge(
      "id" => ID, "repo" => @root, "worktree" => @folder, "common" => @root,
      "status" => "ready", "base" => BASE, "branch" => "feature/test", "grants" => ["edit"],
      "session" => "session:owned", "account" => "personal", "plan" => "Test",
      "attempts" => [], "operations" => [], "decisions" => {}, "checks" => [], "ci" => "pending")
    @head = SHA
    @dirty = false
    @calls = []
    @exit = 0
    @output = {"status" => "done", "summary" => "Checked"}
    @run.define_singleton_method(:require_skills) { |*| }
    test = self
    @run.define_singleton_method(:preflight) { |*| test.preflight }
    @run.define_singleton_method(:git) { |cwd, *args| test.git(cwd, *args) }
    @run.define_singleton_method(:call) { |argv, cwd, **opts| test.call(argv, cwd, **opts) }
    approve
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def preflight
    raise Adapters::Blocked, @configuration_error if @configuration_error
  end

  def approve(grants = %w[edit], checks: {}, scenarios: [], publication: nil)
    checks = checks.transform_values { |argv| {"argv" => argv, "effects" => "Local test data only"} }
    scope = {"port" => 43210, "checks" => checks, "scenarios" => scenarios}
    scope["publication"] = publication if publication
    @state.merge!("grants" => grants, "scope" => scope)
    @run.validate_scope(@state)
    @state["binding"] = @run.digest(@state.slice(*Workflow::BINDING))
    @state["session_binding"] = @run.digest([@state["binding"], @state["session"]])
  end

  def git(cwd, *args)
    return "" if @setup && %w[status branch].include?(args.first) && args.last != "--show-current"
    case args
    when %w[rev-parse --show-toplevel] then cwd
    when %w[rev-parse --path-format=absolute --git-common-dir] then @root
    when %w[branch --show-current] then @state["branch"]
    when %w[rev-parse HEAD] then @head
    when %w[status --porcelain --untracked-files=all] then @dirty ? " M file" : ""
    else
      case args.first
      when "rev-list" then @head
      when "verify-commit" then raise Adapters::Blocked, "unsigned" if @unsigned
      when "merge-base" then ""
      when "remote" then @remote || "git@github.com:owner/project.git"
      when "check-ref-format" then args.last
      when "ls-remote"
        sha = args.last == "refs/heads/main" ? BASE : @published
        sha ? "#{sha}\t#{args.last}" : ""
      else raise "Unexpected Git call #{args.inspect}"
      end
    end
  end

  def call(argv, cwd, **opts)
    @calls << [argv, cwd, opts]
    case argv.first
    when "wt"
      path = argv[argv.index("--path") + 1]
      Dir.mkdir(path)
      [{branch: "feature/test", created_branch: true, path: path}.to_json, "", 1]
    when "rex"
      return [{session_id: "session:owned"}.to_json, "", 1] if argv[1] == "new"
      return [{sessions: [{session_id: "session:owned", label: "orchestrate-#{ID}"}]}.to_json, "", 0] if argv[1] == "ls"
      [{block_ids: ["block:owned"]}.to_json, "", @exit]
    when "gh" then [@github.to_json, "", 0]
    else
      @dirty = true if @dirty_after
      ["private output", "", @exit]
    end
  end

  def blocked(reason, &block)
    assert_equal reason, assert_raises(Adapters::Blocked, &block).message
  end

  def candidate(grants = %w[edit check commit], scenarios: [], publication: nil)
    approve(grants, checks: {"unit" => ["bin/test", "unit"], "lint" => ["bin/lint"]},
            scenarios: scenarios, publication: publication)
    capture_io { %w[unit lint].each { |label| @run.check(@folder, @state, label, @head) } }
    @state["verifier"] = @head
  end

  def review(findings = [])
    @output.merge("reviewed_commits" => [SHA], "ponytail_commits" => [SHA], "ponytail_final" => true,
                  "coverage_gaps" => [], "verdict" => findings.empty? ? "approved" : "request-changes",
                  "findings" => findings)
  end

  def result(role, output, exit_code: 0, cli_exit: 0)
    number = @state["attempts"].size + 1
    attempt = {"number" => number, "role" => role, "sha" => SHA, "block" => "block:owned",
               "exit" => exit_code, "status" => "dispatching"}
    @state["attempts"] << attempt
    @state["status"] = "dispatching"
    Dir.mkdir("#{@folder}/#{number}")
    data = attempt.slice("role", "number", "sha").merge("status" => "done", "cli_exit" => cli_exit,
                                                         "conversation" => SESSION, "output" => output)
    @run.save("#{@folder}/#{number}/result.json", data)
    attempt
  end

  def test_profiles_are_independent_of_active_profile
    config = JSON.parse(File.read(File.join(__dir__, "profiles.json")))
    path = "#{@folder}/profiles.json"
    @run.save(path, config.merge("active" => "gemini"))
    gemini = @run.profile(path)
    assert_equal "gemini-4-neon-high", gemini["agents"]["implementer"]["model"]
    assert_equal "claude-opus-5-5", @run.profile(path, name: "claude")["agents"]["implementer"]["model"]
    assert_equal @state["browser_profile"], gemini["browser_profile"]
    assert_equal 3, gemini["limit"]
    config["profiles"]["claude"]["reviewer"] = "opus"
    @run.save(path, config)
    blocked("Reviewer requires read-only Codex") { @run.profile(path, name: "claude") }
  end

  def test_check_and_dispatch_require_grants_before_execution
    blocked("check grant required") { @run.check(@folder, @state, "unit", "git", "push", "origin", "feature/test") }
    @state["grants"] = []
    blocked("edit grant required") { @run.launch(@folder, @state, ["implementer"]) }
    @state["status"] = "dispatching"
    @state["attempts"] << {"role" => "implementer", "number" => 1, "sha" => SHA}
    Dir.mkdir("#{@folder}/1", 0700)
    assert_equal 1, @run.worker(@folder, @state, "1")
    assert_equal "edit grant required", JSON.parse(File.read("#{@folder}/1/result.json"))["reason"]
    assert_empty @calls
  end

  def test_check_uses_only_approved_argv_and_private_resources
    approve(%w[edit check], checks: {"unit" => ["bin/rails", "test"]})
    blocked("Expected an approved check label and exact SHA") { @run.check(@folder, @state, "unit", SHA, "git", "push") }
    blocked("Expected an approved check label and exact SHA") { @run.check(@folder, @state, "other", SHA) }
    @state["scope"]["checks"]["unit"]["argv"] << "extra"
    blocked("Approved scope changed") { @run.check(@folder, @state, "unit", SHA) }
    assert_empty @calls
    approve(%w[edit check], checks: {"unit" => ["bin/rails", "test"]})
    capture_io { @run.check(@folder, @state, "unit", SHA) }
    argv, cwd, opts = @calls.last
    assert_equal ["bin/rails", "test"], argv
    assert_equal @folder, cwd
    assert opts[:isolated]
    assert_equal "orchestrate_#{ID}", opts[:env]["ORCHESTRATE_DATABASE"]
    assert_equal "43210", opts[:env]["PORT"]
    refute_includes File.read("#{@folder}/state.json"), "private output"
    blocked("Invalid approved check") { approve(%w[edit check], checks: {"push" => %w[git push origin]}) }
  end

  def test_latest_clean_checks_for_every_label
    candidate
    assert_equal [SHA], @run.candidate(@state, SHA, "reviewer")
    @state["checks"].pop
    blocked("Latest required checks must pass on the clean candidate") { @run.candidate(@state, SHA, "reviewer") }
    capture_io { @run.check(@folder, @state, "lint", SHA) }
    @exit = 1
    capture_io { @run.check(@folder, @state, "unit", SHA) }
    blocked("Latest required checks must pass on the clean candidate") { @run.candidate(@state, SHA, "verifier") }
    @dirty = true
    count = @calls.size
    blocked("Dirty candidate") { @run.check(@folder, @state, "unit", SHA) }
    assert_equal count, @calls.size
    @dirty = false
    @unsigned = true
    blocked("unsigned") { @run.candidate(@state, SHA, "check") }
  end

  def test_recovery_revalidates_sha_and_exits
    candidate
    attempt = result("reviewer", review)
    @head = "d" * 40
    capture_io { @run.recover(@folder, @state, []) }
    assert_equal "HEAD changed during dispatch", attempt["reason"]
    refute @state.key?("reviewer")
    assert_empty @state["checks"]
    @head = SHA
    candidate
    [nil, 1].each do |exit_code|
      attempt = result("reviewer", review, exit_code: exit_code)
      capture_io { @run.recover(@folder, @state, []) }
      assert_equal "Unknown or failed execution outcome", attempt["reason"]
      refute @state.key?("reviewer")
    end
    attempt = result("reviewer", review, cli_exit: nil)
    capture_io { @run.finish(@folder, @state) }
    assert_equal "Unknown or failed execution outcome", attempt["reason"]
  end

  def test_fresh_reviewer_with_existing_conversation
    candidate
    result("reviewer", review)
    capture_io { @run.finish(@folder, @state) }
    assert_equal SESSION, @state["attempts"].last["conversation"]
    blocked("Reviewer must start fresh") { @run.launch(@folder, @state, %w[reviewer --resume]) }
    args = @run.command(@state["agents"]["reviewer"], "reviewer", "schema.json")
    assert_includes args, "read-only"
    assert_includes args, "never"
    assert_equal ["-c", 'approval_policy="never"'], args.slice(args.index("exec") + 1, 2)
    assert_includes args, "user"
    refute_includes args, "auto_review"
    %w[implementer verifier acceptance].each do |role|
      args = @run.command(@state["agents"]["reviewer"], role, "schema.json")
      refute_includes args, "--sandbox"
      refute_includes args, "-a"
      refute_includes args, 'approval_policy="never"'
    end
  end

  def test_rex_receives_resolved_state_home_and_worker_path
    root = File.join(@root, "state", "orchestrate")
    FileUtils.mkdir_p(root)
    folder = File.join(root, ID)
    Dir.mkdir(folder, 0700)
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(folder, @state, ["implementer"])
    end
    argv = @calls.last.first
    assert_equal ["XDG_STATE_HOME=#{File.dirname(root)}", "PATH=#{@state['attempts'].last['path']}"],
                 argv.each_index.filter_map { |i| argv[i + 1] if argv[i] == "--env" }
    assert_equal [folder, "1"], argv.last(2)
  end

  def test_only_confirmed_pre_dispatch_failures_are_exempt
    @exit = 1
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["implementer"])
    end
    capture_io { @run.recover(@folder, @state, ["--unstarted"]) }
    assert @state["attempts"].last["pre_dispatch"]
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["implementer"])
    end
    assert_equal 0, @state["attempts"].last["round"]
    @configuration_error = "Configuration error"
    assert_equal 1, @run.worker(@folder, @state, "2")
    assert_raises(Errno::EEXIST) { @run.recover(@folder, @state, ["--unstarted"]) }
    capture_io { @run.recover(@folder, @state, []) }
    assert @state["attempts"].last["pre_dispatch"]
    assert_equal "Configuration error", @state["attempts"].last["reason"]
    @configuration_error = nil
    @exit = 0
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["implementer"])
    end
    assert_equal 0, @state["attempts"].last["round"]
    assert_equal 1, @run.worker(@folder, @state, "3")
    capture_io { @run.recover(@folder, @state, []) }
    refute @state["attempts"].last["pre_dispatch"]
    blocked("Provide assigned fixes") { @run.launch(@folder, @state, ["implementer"]) }
  end

  def test_unknown_exit_and_legacy_attempts_still_count
    @state["attempts"] << {"number" => 1, "role" => "implementer", "status" => "failed",
                           "reason" => "Worker never started"}
    task = File.join(@root, "task")
    File.write(task, "Fix it")
    @exit = nil
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["implementer", "--task", task])
    end
    assert_equal 1, @state["attempts"].last["round"]
    capture_io { @run.recover(@folder, @state, ["--unstarted"]) }
    refute @state["attempts"].last["pre_dispatch"]
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["implementer", "--task", task])
    end
    assert_equal 2, @state["attempts"].last["round"]
  end

  def test_blocked_implementer_attempts_consume_rounds
    candidate
    @state.merge!("reviewer" => SHA, "acceptance" => SHA, "ci" => {"sha" => SHA, "status" => "passed"})
    task = "#{@root}/task"
    File.write(task, "Fix the parser")
    @state["attempts"] << {"role" => "implementer", "number" => 1, "status" => "done", "conversation" => SESSION}
    3.times do |n|
      blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
        @run.launch(@folder, @state, ["implementer", "--resume", "--task", task])
      end
      assert_equal n + 1, @state["attempts"].last["round"]
      assert_empty @state["checks"]
      %w[verifier reviewer acceptance signed].each { |key| refute @state.key?(key) }
      assert_equal "pending", @state["ci"]
      attempt = @state["attempts"].last
      @run.save("#{@folder}/#{attempt['number']}/result.json",
                attempt.slice("number", "role", "sha", "resume").merge("status" => "blocked", "conversation" => SESSION))
      capture_io { @run.recover(@folder, @state, []) }
    end
    blocked("Fix limit reached") { @run.launch(@folder, @state, ["implementer", "--resume", "--task", task]) }
    assert_equal 3, @calls.count { |argv, _, _| argv.first == "rex" }
  end

  def test_complete_review_and_accepted_rejections
    candidate
    finding = {"key" => "parser-empty", "path" => "test.rb", "issue" => "Empty input", "line" => 1}
    attempt = result("reviewer", review([finding]))
    capture_io { @run.finish(@folder, @state) }
    blocked("Complete review and finding dispositions required") { @run.candidate(@state, SHA, "acceptance") }
    @run.decide(@state, "parser-empty", "reject", "Approved")
    attempt = result("reviewer", review([finding.merge("line" => 2)]))
    capture_io { @run.finish(@folder, @state) }
    assert_equal "Approved", attempt.dig("findings", 0, "prior_rejection", "reason")
    assert_equal [SHA], @run.candidate(@state, SHA, "acceptance")
    %w[issue path].each do |field|
      changed = result("reviewer", review([finding.merge(field => "Different #{field}")]))
      capture_io { @run.finish(@folder, @state) }
      refute changed["findings"].first.key?("prior_rejection")
      blocked("Complete review and finding dispositions required") { @run.candidate(@state, SHA, "acceptance") }
    end
    @run.decide(@state, finding["key"], "resolved", "Verified")
    attempt = result("reviewer", review([finding]))
    capture_io { @run.finish(@folder, @state) }
    blocked("Complete review and finding dispositions required") { @run.candidate(@state, SHA, "acceptance") }
    @run.decide(@state, finding["key"], "reject", "Approved")
    attempt["coverage_gaps"] << "Missing scenario"
    blocked("Complete review and finding dispositions required") { @run.candidate(@state, SHA, "acceptance") }
    %w[verdict ponytail_final coverage_gaps].each do |key|
      blocked("Invalid handoff") { @run.validate_output("reviewer", review.except(key)) }
    end
    blocked("Incomplete review coverage") { @run.evidence(@state, attempt, review.merge("ponytail_final" => false)) }
    blocked("Incomplete review coverage") { @run.evidence(@state, attempt, review.merge("ponytail_commits" => [])) }
  end

  def test_planned_acceptance_does_not_hide_other_review_gaps
    candidate(%w[edit check commit acceptance], scenarios: ["Save"])
    gap = "Browser acceptance pending"
    attempt = result("reviewer", review.merge("coverage_gaps" => [gap, "Unverified requirement"]))
    capture_io { @run.finish(@folder, @state) }
    blocked("Unknown current review gap") { @run.defer_acceptance(@state, SHA, "Other") }
    @run.defer_acceptance(@state, SHA, gap)
    blocked("Complete review and finding dispositions required") { @run.candidate(@state, SHA, "acceptance") }
    assert_equal [gap, "Unverified requirement"], attempt["coverage_gaps"]
    attempt["coverage_gaps"] = [gap]
    assert_equal [SHA], @run.candidate(@state, SHA, "acceptance")
    assert_equal "acceptance_pending", @run.integration(@state)
    @state["acceptance"] = BASE
    blocked("Acceptance required") { @run.candidate(@state, SHA, "ci") }
    @state["acceptance"] = SHA
    assert_equal "ci_pending", @run.integration(@state)
    result("reviewer", review.merge("coverage_gaps" => [gap]))
    capture_io { @run.finish(@folder, @state) }
    blocked("Complete review and finding dispositions required") { @run.candidate(@state, SHA, "acceptance") }
  end

  def test_verification_and_acceptance_evidence
    candidate(%w[edit check commit acceptance], scenarios: ["Sign in", "Sign out"])
    verifier = {"role" => "verifier", "sha" => SHA}
    output = @output.merge("checks" => %w[unit lint], "signatures" => [SHA], "sha" => SHA)
    blocked("Verifier evidence mismatch") { @run.evidence(@state, verifier, output.merge("checks" => ["unit"])) }
    @run.evidence(@state, verifier, output)
    result("reviewer", review)
    capture_io { @run.finish(@folder, @state) }
    attempt = {"role" => "acceptance", "sha" => SHA, "server" => "123"}
    @run.define_singleton_method(:verify_server) { |*| }
    @state["browser"] = {"tab" => "t1"}
    @run.define_singleton_method(:owned_tab) { |*, **| "t1" }
    scenarios = ["Sign in", "Sign out"].map { |name| {"scenario" => name, "result" => "passed", "observed" => "OK"} }
    output = @output.merge("app" => "http://127.0.0.1:43210", "sha" => SHA, "scenarios" => scenarios)
    blocked("Acceptance evidence mismatch") { @run.evidence(@state, attempt, output.merge("app" => "http://localhost")) }
    blocked("Acceptance evidence mismatch") { @run.evidence(@state, attempt, output.merge("scenarios" => scenarios.take(1))) }
    @run.evidence(@state, attempt, output)
    assert_equal SHA, @state["acceptance"]
  end

  def test_claude_requires_permission_outcome_and_identity
    agent = @state["agents"]["implementer"]
    path = "#{@folder}/schema.json"
    @run.save(path, @run.schema("implementer"))
    args = @run.command(agent, "implementer", path, SESSION)
    refute_includes args, "--permission-mode"
    refute_includes args, "--allowedTools"
    assert_includes args, SESSION
    envelope = {type: "result", subtype: "success", session_id: SESSION, modelUsage: {agent["model"] => {}},
                is_error: false, permission_denials: [], structured_output: @output}
    parse = ->(data) { @run.parse(agent, [data.to_json, "", 0], {"role" => "implementer"}) }
    assert_equal @output, parse.call(envelope)
    blocked("Claude error or permission outcome missing") { parse.call(envelope.except(:permission_denials)) }
    blocked("Claude error or permission outcome missing") { parse.call(envelope.merge(permission_denials: [{}])) }
    blocked("Claude model mismatch") { parse.call(envelope.merge(modelUsage: {"other" => {}})) }
    blocked("Unsupported account") { @run.environment("unknown", @folder) }
    assert_equal File.join(Dir.home, ".claude-work"), @run.environment("work", @folder)["CLAUDE_CONFIG_DIR"]
  end

  def test_handoff_summary_only_shortens_verified_git_ids
    agent = @state["agents"]["implementer"]
    envelope = {type: "result", subtype: "success", session_id: SESSION, modelUsage: {agent["model"] => {}},
                is_error: false, permission_denials: []}
    parse = lambda do |summary|
      result = envelope.merge(structured_output: @output.merge("summary" => summary))
      @run.parse(agent, [result.to_json, "", 0], {"role" => "implementer"}, verified_shas: [BASE, SHA])
    end
    assert_equal "HEAD #{BASE[0, 12]} is unchanged", parse.call("HEAD #{BASE} is unchanged")["summary"]
    ["d" * 40, "e" * 64, "token=#{BASE}", "Bearer #{SHA}", "sk-#{SHA}", "#{BASE}extra"].each do |text|
      blocked("Sensitive or invalid input") { parse.call(text) }
    end
    blocked("Sensitive or invalid input") { @run.safe(BASE) }
    candidate
    verifier = {"role" => "verifier", "sha" => SHA}
    evidence = @output.merge("sha" => SHA, "checks" => %w[unit lint], "signatures" => [SHA])
    @run.evidence(@state, verifier, evidence)
    assert_equal SHA, evidence["sha"]
    blocked("Verifier evidence mismatch") { @run.evidence(@state, verifier, evidence.merge("sha" => BASE)) }
  end

  def test_claude_edit_permissions_come_only_from_the_approved_worktree_paths
    @state["scope"]["edit_paths"] = ["quantity.rb", "spec/quantity_test.rb"]
    @state["binding"] = @run.digest(@state.slice(*Workflow::BINDING))
    @state["session_binding"] = @run.digest([@state["binding"], @state["session"]])
    Dir.mkdir("#{@folder}/spec")
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["implementer"])
    end
    @run.worker(@folder, @state, "1")
    argv, cwd, opts = @calls.last
    assert_equal @folder, cwd
    assert_equal "Edit(/#{@folder}/quantity.rb),Edit(/#{@folder}/spec/quantity_test.rb)",
                 argv.fetch(argv.index("--allowedTools") + 1)
    refute_includes argv, "--permission-mode"
    assert_equal File.join(Dir.home, ".claude"), opts[:env]["CLAUDE_CONFIG_DIR"]
    assert_equal "#{@folder}/1", opts[:env]["TMPDIR"]
    assert_equal @state["attempts"].last["path"], opts[:env]["PATH"]
    %w[acceptance verifier].each do |role|
      args = @run.command(@state["agents"]["implementer"], role, "#{@folder}/1/schema.json",
                          edit_paths: ["#{@folder}/quantity.rb"])
      refute_includes args, "--allowedTools"
    end
  end

  def test_claude_rejects_unsafe_paths_before_provider_execution
    %w[../outside /absolute *.rb lib/** .git/config a,b.rb a)b.rb lib//file.rb].each do |path|
      @state["scope"]["edit_paths"] = [path]
      blocked("Invalid approved edit paths") { @run.validate_scope(@state) }
    end
    @state["scope"]["edit_paths"] = ["lib/file.rb"]
    @state["binding"] = @run.digest(@state.slice(*Workflow::BINDING))
    @state["session_binding"] = @run.digest([@state["binding"], @state["session"]])
    File.symlink(@root, "#{@folder}/lib")
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["implementer"])
    end
    assert_equal 1, @run.worker(@folder, @state, "1")
    assert_equal "Unsafe approved edit path", JSON.parse(File.read("#{@folder}/1/result.json"))["reason"]
    assert_equal ["rex"], @calls.map { |argv, _, _| argv.first }
  end

  def test_codex_turn_identity_and_failed_commands
    agent = @state["agents"]["reviewer"]
    events = [{type: "thread.started", thread_id: SESSION},
              {type: "item.completed", item: {type: "agent_message", text: review.to_json}},
              {type: "turn.completed"}]
    turn = {"model" => agent["model"], "effort" => agent["effort"], "approval_policy" => "never",
            "approvals_reviewer" => "user", "sandbox_policy" => {"type" => "read-only"},
            "permission_profile" => {"type" => "managed", "network" => "restricted",
                                     "file_system" => {"type" => "restricted", "entries" => [{"access" => "read"}]}}}
    @run.define_singleton_method(:codex_turn) { |*| turn }
    parse = -> { @run.parse(agent, [events.map(&:to_json).join("\n"), "", 0], {"role" => "reviewer"},
                            env: {"CODEX_HOME" => @root}, cwd: @folder) }
    assert_equal review, parse.call
    turn["approval_policy"] = "on-request"
    blocked("Reviewer policy mismatch", &parse)
    turn["approval_policy"] = "never"
    turn["approvals_reviewer"] = "auto_review"
    blocked("Reviewer policy mismatch", &parse)
    turn["approvals_reviewer"] = "user"
    turn["model"] = "fallback"
    blocked("Codex model or effort mismatch", &parse)
    turn["model"] = agent["model"]
    command = {id: "cmd", type: "command_execution", status: "in_progress"}
    events.insert(1, {type: "item.started", item: command})
    blocked("Codex tool unfinished", &parse)
    events.insert(2, {type: "item.completed", item: command.merge(id: "other", status: "completed", exit_code: 0)})
    blocked("Codex tool unfinished", &parse)
    events.delete_at(2)
    events.insert(2, {type: "item.completed", item: command.merge(status: "completed", exit_code: 0)})
    assert_equal review, parse.call
    events.slice!(1, 2)
    tool = {id: "mcp", type: "mcp_tool_call", status: "completed", error: {message: "Tool error"}}
    events.insert(1, {type: "item.completed", item: tool})
    blocked("Codex tool failed", &parse)
    events[1][:item] = tool.except(:error).merge(result: {isError: true})
    blocked("Codex tool failed", &parse)
    events.delete_at(1)
    events.insert(1, {type: "item.completed", item: {type: "command_execution", status: "completed",
                                                    exit_code: 1, aggregated_output: "rejected by user"}})
    blocked("Codex command failed or denied", &parse)
  end

  def test_gemini_offline
    agent = @run.profile(name: "gemini")["agents"]["implementer"]
    args = @run.command(agent, "implementer", "schema.json", SESSION)
    assert_includes args, agent["model"]
    assert_includes args, SESSION
    refute_includes args, "--mode"
    init = {event: "init", init: {model: agent["model"], permission_mode: "request-review"}}
    result = {event: "result", result: {conversation_id: SESSION, status: "SUCCESS", structured_output: @output}}
    parse = ->(err) { @run.parse(agent, [[init, result].map(&:to_json).join("\n"), err, 0], {"role" => "implementer"}) }
    assert_equal @output, parse.call("")
    blocked("CLI failed or permission required") { parse.call("requires approval") }
    @output["summary"] = "token=private-value"
    blocked("Sensitive or invalid input") { parse.call("") }
    blocked("Antigravity account and login verification unavailable") do
      Workflow.new.preflight(agent, @folder, @run.environment("personal", @folder))
    end
  end

  def test_publication_reconciliation
    candidate(%w[edit check commit push draft], publication: TARGET)
    @remote = "https://github.com/other/project.git"
    blocked("Publication remote mismatch") { @run.prepare(@folder, @state, "push", SHA) }
    @remote = nil
    capture_io { @run.prepare(@folder, @state, "push", SHA) }
    persisted = JSON.parse(File.read("#{@folder}/state.json"))
    assert_equal TARGET, persisted["intent"]["target"]
    blocked("Publication outcome unknown") { @run.recover(@folder, @state, []) }
    @published = SHA
    capture_io { @run.recover(@folder, @state, []) }
    @github = []
    capture_io { @run.prepare(@folder, @state, "draft", SHA) }
    @github = [{"number" => 7, "headRefName" => "feature/test", "headRefOid" => SHA,
                "baseRefName" => "wrong", "isCrossRepository" => false, "isDraft" => true,
                "state" => "OPEN", "url" => "https://github.com/owner/project/pull/7"}]
    blocked("Draft PR identity mismatch") { @run.recover(@folder, @state, []) }
    @github.first["baseRefName"] = "main"
    capture_io { @run.recover(@folder, @state, []) }
    assert_equal 7, @state["draft"]["number"]
    @head = "d" * 40
    candidate(%w[edit check commit push draft], publication: TARGET)
    capture_io { @run.prepare(@folder, @state, "push", @head) }
    @published = @head
    blocked("Draft PR identity mismatch") { @run.recover(@folder, @state, []) }
    @github.first["headRefOid"] = @head
    @github.first["number"] = 8
    @github.first["url"] = "https://github.com/owner/project/pull/8"
    blocked("Draft PR identity mismatch") { @run.recover(@folder, @state, []) }
    @github.first["number"] = 7
    @github.first["url"] = "https://github.com/owner/project/pull/7"
    capture_io { @run.recover(@folder, @state, []) }
    assert_equal @head, @state["draft"]["sha"]
    assert_equal SHA, @state["operations"].find { |op| op["kind"] == "draft" }["sha"]
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, ["reviewer"])
    end
    @run.worker(@folder, @state, @state["attempts"].last["number"].to_s)
    prompt = @calls.last[2].fetch(:input)
    assert_includes prompt, "Confirmed draft: #{@state['draft'].to_json}"
    assert @calls.select { |argv, _, _| argv.first == "gh" }.all? { |argv, _, _| argv[1, 2] == %w[pr list] }
  end

  def test_recover_partial_worktrunk_and_rex_once
    @head = BASE
    @state["status"] = "creating worktree"
    @state.delete("session")
    @state["wt"] = {"created_branch" => true, "branch" => "feature/test", "path" => @folder, "exit" => 1}
    blocked("Rex outcome needs reconciliation") { @run.recover(@folder, @state, []) }
    assert_equal "creating session", @state["status"]
    assert_equal "session:owned", JSON.parse(File.read("#{@folder}/state.json"))["session"]
    assert_equal 0, @run.recover(@folder, @state, [])
    assert_equal "ready", @state["status"]
    assert_equal %w[new ls], @calls.map { |argv, _, _| argv[1] }
  end

  def test_interrupted_worker
    @state["status"] = "dispatching"
    @state["attempts"] << {"role" => "implementer", "number" => 1, "sha" => SHA}
    Dir.mkdir("#{@folder}/1", 0700)
    File.write("#{@folder}/1/started", "123")
    capture_io { @run.recover(@folder, @state, ["--interrupted", SESSION]) }
    assert_equal "blocked", @state["attempts"].last["status"]
    assert_equal SESSION, @state["attempts"].last["conversation"]
    assert_equal 0600, File.stat("#{@folder}/1/result.json").mode & 0777
  end

  def test_server_identity_before_acceptance
    blocked("Acceptance requires the owned server PID") { @run.verify_server(@state, nil) }
    listener = ["p42", "u#{Process.uid}", "n127.0.0.1:43210"]
    path = ["p42", "n#{@folder}"]
    @run.define_singleton_method(:checked) { |argv, _| (argv.include?("-d") ? path : listener).join("\n") }
    @run.verify_server(@state, "42")
    blocked("Isolated listener mismatch") { @run.verify_server(@state, "43") }
    path[1] = "n/other"
    blocked("Server worktree mismatch") { @run.verify_server(@state, "42") }
    listener << "p43"
    blocked("Isolated listener mismatch") { @run.verify_server(@state, "42") }
  end

  def test_browser_ownership_and_shared_profile_lease
    candidate(%w[edit check commit acceptance], scenarios: ["Save"])
    session = "orchestrate-#{ID}-1"
    tabs = [{"tabId" => "t1", "appTabId" => "tab-1", "label" => session, "openedBy" => session,
             "url" => "http://127.0.0.1:43210/records", "openedBySession" => true},
            {"tabId" => "t2", "openedBySession" => false}]
    profiles = [{"name" => @state["browser_profile"], "id" => "p-agents"}]
    commands = []
    @run.define_singleton_method(:checked) do |argv, _|
      commands << argv
      if argv == %w[ardia tabs --json]
        {profiles: profiles}.to_json
      elsif argv == %w[ardia tabs --flat --json]
        [{id: "tab-1", profile: "p-agents", url: tabs.first["url"]}].to_json
      else
        tabs.shift if argv.last(3) == %w[tab close t1]
        {success: true, data: {tabs: tabs}}.to_json
      end
    end
    attempt = {"number" => 1}
    @state["attempts"] << attempt
    @run.open_browser(@folder, @state, attempt)
    assert_equal "t1", attempt.dig("browser", "tab")
    assert_includes commands, ["ardia", "browse", "--session", session, "--json", "tab", "new",
                               "--profile", @state["browser_profile"], "--background", "--label",
                               session, "http://127.0.0.1:43210"]
    other_id = "e" * 32
    other_folder = File.join(@root, other_id)
    Dir.mkdir(other_folder, 0700)
    other = @state.except("browser").merge("id" => other_id, "worktree" => other_folder,
      "session" => "session:other", "status" => "ready", "acceptance" => SHA,
      "ci" => {"status" => "passed", "sha" => SHA}, "reviewer" => SHA,
      "attempts" => [review.merge("role" => "reviewer", "sha" => SHA, "number" => 1)])
    other["binding"] = @run.digest(other.slice(*Workflow::BINDING))
    other["session_binding"] = @run.digest([other["binding"], other["session"]])
    @run.define_singleton_method(:verify_server) { |*| }
    blocked("Ardia profile already in use") do
      @run.launch(other_folder, other, %w[acceptance --server 42])
    end
    persisted = JSON.parse(File.read("#{other_folder}/state.json"))
    assert_equal "ready", persisted["status"]
    assert_equal "blocked", persisted["attempts"].last["status"]
    assert_equal "Ardia profile already in use", persisted["attempts"].last["reason"]
    refute persisted.key?("acceptance")
    assert_equal "pending", persisted["ci"]
    assert_equal session, File.read(@state["browser"]["lease"])
    assert_equal 1, commands.count { |argv| argv.include?("new") }
    refute @calls.any? { |argv, _, _| argv.first == "rex" }
    tabs.first["openedBy"] = "other"
    blocked("Ardia tab ownership mismatch") { @run.close_browser(@state) }
    tabs.first["openedBy"] = session
    %w[https://127.0.0.1:43210 http://127.0.0.1:43211 http://127.0.0.1:43210@other.test].each do |url|
      tabs.first["url"] = url
      blocked("Ardia tab origin mismatch") { @run.owned_tab(@state) }
    end
    @run.close_browser(@state)
    assert_equal ["t2"], tabs.map { |tab| tab["tabId"] }
    refute commands.flatten.include?("--all")
    profiles.clear
    blocked("Missing or ambiguous Ardia profile") { @run.open_browser(@folder, @state, attempt) }
  end

  def test_ardia_permission_is_scoped_to_one_worker
    blocked("Ardia skill permission is for Claude acceptance only") do
      @run.launch(@folder, @state, %w[implementer --allow-ardia-skill])
    end
    prepare_acceptance("--allow-ardia-skill")
    argv = @calls.last.first
    assert_equal "--allow-ardia-skill", argv.last
    refute_includes File.read("#{@folder}/state.json"), "--allow-ardia-skill"
    @run.worker(@folder, @state, "2", argv.last)
    assert_equal ["--allowedTools", "Skill(ardia)"], @calls.last.first.last(2)
  end

  def prepare_acceptance(*options)
    candidate(%w[edit check commit acceptance], scenarios: ["Save"])
    result("reviewer", review)
    capture_io { @run.finish(@folder, @state) }
    @run.define_singleton_method(:verify_server) { |*| }
    app = "http://127.0.0.1:43210"
    session = "orchestrate-#{ID}-2"
    tab = {"tabId" => "t1", "appTabId" => "tab-1", "label" => session, "openedBy" => session,
           "url" => app, "openedBySession" => true}
    inventory = {"id" => "tab-1", "profile" => "p-agents", "url" => app}
    @run.define_singleton_method(:checked) do |argv, _|
      case argv
      when %w[ardia tabs --json] then {profiles: [{name: "Agents", id: "p-agents"}]}.to_json
      when %w[ardia tabs --flat --json] then [inventory].to_json
      else {success: true, data: {tabs: [tab]}}.to_json
      end
    end
    blocked("Dispatch unresolved. Inspect the owned Rex block before retrying") do
      @run.launch(@folder, @state, %w[acceptance --server 42] + options)
    end
    [app, tab, inventory]
  end

  def test_acceptance_rechecks_origin_before_worker_and_on_evidence
    app, tab, inventory = prepare_acceptance
    inventory["url"] = "https://other.test"
    assert_equal 1, @run.worker(@folder, @state, "2")
    assert_equal "Ardia tab origin mismatch", JSON.parse(File.read("#{@folder}/2/result.json"))["reason"]
    refute @calls.any? { |argv, _, _| argv.first == "claude" }
    inventory["url"] = app
    tab["url"] = "https://other.test"
    output = @output.merge("app" => app, "sha" => SHA,
                           "scenarios" => [{"scenario" => "Save", "observed" => "Saved", "result" => "passed"}])
    blocked("Ardia tab origin mismatch") { @run.evidence(@state, @state["attempts"].last, output) }
    refute @state.key?("acceptance")
  end

  def test_dirty_after_check_and_interruption_do_not_credit_prior_pass
    candidate
    @exit = nil
    blocked("Unknown check outcome") { @run.check(@folder, @state, "unit", SHA) }
    persisted = JSON.parse(File.read("#{@folder}/state.json"))
    assert_equal "checking", persisted["status"]
    assert_nil persisted["checks"].last["exit"]
    assert_equal 1, @run.recover(@folder, @state, ["--interrupted-check"])
    blocked("Latest required checks must pass on the clean candidate") { @run.candidate(@state, SHA, "reviewer") }
    @exit = 0
    @dirty_after = true
    blocked("Dirty candidate") { @run.check(@folder, @state, "unit", SHA) }
    assert_empty @state["checks"]
  end

  def test_blocked_approval_and_account_mismatch
    @state["scope"]["checks"] = {"test" => {"argv" => ["bin/test"]}}
    @state["grants"] << "check"
    blocked("Check side effects require explicit approval") { @run.validate_scope(@state) }
    @state["grants"] = %w[edit]
    blocked("commit grant required") { @run.prepare(@folder, @state, "commit", SHA) }
    blocked("push grant required") { @run.prepare(@folder, @state, "push", SHA) }
    agent = @state["agents"]["implementer"]
    env = @run.environment("personal", @folder)
    provider = Workflow.new
    status = {loggedIn: true, authMethod: "claude.ai", apiProvider: "firstParty",
              configDirectory: File.join(Dir.home, ".claude-work")}
    provider.define_singleton_method(:call) { |*, **| [status.to_json, "", 0] }
    blocked("Claude account directory mismatch") { provider.preflight(agent, @folder, env) }
    status[:loggedIn] = false
    blocked("Claude personal or work login required") { provider.preflight(agent, @folder, env) }
  end

  def test_ci_checks_actual_head
    candidate(%w[edit check commit push], publication: TARGET)
    result("reviewer", review)
    capture_io { @run.finish(@folder, @state) }
    @state["push"] = {"sha" => SHA}
    @published = SHA
    @github = [{"headSha" => "d" * 40, "status" => "completed", "conclusion" => "success"}]
    blocked("CI SHA mismatch") { @run.ci(@state) }
    @github.first["headSha"] = SHA
    capture_io { @run.ci(@state) }
    assert_equal "passed", @state.dig("ci", "status")
    assert_equal "ready", @run.integration(@state)
    @state["ci"]["sha"] = BASE
    assert_equal "ci_pending", @run.integration(@state)
    @state["ci"]["sha"] = SHA
    @dirty = true
    assert_equal "blocked", @run.integration(@state)
    refute @state.key?("reviewer")
  end

  def test_idle_integration_status_requires_review_and_dispositions
    candidate
    assert_equal "pending", @run.integration(@state)
    finding = {"key" => "empty", "path" => "test.rb", "issue" => "Missing test", "line" => 1}
    result("reviewer", review([finding]))
    capture_io { @run.finish(@folder, @state) }
    @run.decide(@state, "empty", "fix", "Reproduced")
    assert_equal "ready", @state["status"]
    assert_equal "changes_requested", @run.integration(@state)
    result("reviewer", review)
    capture_io { @run.finish(@folder, @state) }
    assert_equal "ci_pending", @run.integration(@state)
    @state["status"] = "dispatching"
    assert_equal "pending", @run.integration(@state)
  end

  def test_setup_records_worktrunk_failure_before_reconciliation
    @state["status"] = "preflight"
    @state["worktree"] = "#{@root}/worktree"
    @state["binding"] = @run.digest(@state.slice(*Workflow::BINDING))
    @head = BASE
    @setup = true
    blocked("Worktrunk outcome needs reconciliation") { @run.setup(@folder, @state) }
    recorded = JSON.parse(File.read("#{@folder}/state.json"))
    assert_equal 1, recorded.dig("wt", "exit")
    assert_equal @state["worktree"], recorded.dig("wt", "path")
    assert_equal "creating worktree", recorded["status"]
    assert_equal 1, @calls.size
  end

  def test_symlinked_root_is_rejected
    repo = "#{@root}/repo"
    Dir.mkdir(repo)
    path = "#{@root}/link"
    File.symlink(repo, path)
    blocked("State must be outside the repository") { @run.state_root(repo, path) }
  end
end
