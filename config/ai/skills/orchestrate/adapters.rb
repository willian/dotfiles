require "json"
require "open3"

module Adapters
  class Blocked < StandardError; end

  SECRET = %r{bearer\s|(?:password|passwd|secret|token|api[_-]?key|credential)["']?\s*[:=]|(?:gh[pousr]_|github_pat_|sk-|AIza|xox[baprs]-|AKIA|eyJ)[a-z0-9_-]{10,}|-----BEGIN |://[^/\s]+@|[a-z0-9+/=_-]{40,}}i
  DENIAL = /permission denied|requires? approval|soft.denied|not authorized|denied by|not permitted|rejected by user|approval required|authentication required/i
  SHA = /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/
  ID = /\A(?:[0-9a-f]{32}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\z/i

  def ensure_that(condition, reason)
    raise Blocked, reason unless condition
  end

  def safe(text)
    ensure_that(text.is_a?(String) && !SECRET.match?(text), "Sensitive or invalid input")
    text
  end

  def call(args, cwd, input: "", env: {}, isolated: false)
    stdout, stderr, status = Open3.capture3(env, [args.first, args.first], *args.drop(1),
                                            chdir: cwd, stdin_data: input, unsetenv_others: isolated)
    [stdout, stderr, status.exitstatus || 128 + status.termsig]
  end

  def checked(args, cwd, env: {})
    stdout, _, code = call(args, cwd, env: env)
    ensure_that(code == 0, "#{args.first} failed")
    stdout.strip
  end

  def environment(account, temp)
    ensure_that(%w[personal work].include?(account), "Unsupported account")
    suffix = account == "work" ? "-work" : ""
    env = {"CLAUDE_CONFIG_DIR" => File.join(Dir.home, ".claude#{suffix}"),
           "CODEX_HOME" => File.join(Dir.home, ".codex#{suffix}"), "TMPDIR" => temp}
    %w[CLAUDECODE CLAUDE_CODE_ENTRYPOINT ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
       ANTHROPIC_BASE_URL ANTHROPIC_MODEL OPENAI_API_KEY OPENAI_BASE_URL CODEX_API_KEY
       CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY].each { |key| env[key] = nil }
    env
  end

  def policy(agent, role)
    provider, model, effort = agent.fetch_values("provider", "model", "effort")
    ensure_that(%w[codex claude agy].include?(provider) && /\A[\w.-]+\z/.match?(model) &&
                /\A[a-z]+\z/.match?(effort), "Unsupported provider configuration")
    ensure_that(role != "reviewer" || provider == "codex", "Reviewer requires read-only Codex")
    ensure_that(role != "orchestrator" || provider == "codex", "Orchestrator requires Codex")
    ensure_that(provider != "agy" || model.end_with?("-#{effort}"), "Antigravity model/effort mismatch")
  end

  def preflight(agent, cwd, env)
    provider, model, effort = agent.fetch_values("provider", "model", "effort")
    case provider
    when "codex"
      out, err, code = call(%w[codex login status], cwd, env: env)
      ensure_that(code == 0 && (out + err).lines.map(&:strip).include?("Logged in using ChatGPT"),
                  "Codex ChatGPT login required")
      models = JSON.parse(checked(%w[codex debug models], cwd, env: env)).fetch("models")
      selected = models.select { |m| m["slug"] == model }
      ensure_that(selected.size == 1 && selected.first["supported_reasoning_levels"].any? { |l| l["effort"] == effort },
                  "Codex model or effort unavailable")
    when "claude"
      out, _, code = call(%w[claude auth status], cwd, env: env)
      status = JSON.parse(out)
      ensure_that(code == 0 && status["loggedIn"] == true && status["authMethod"] == "claude.ai" &&
                  status["apiProvider"] == "firstParty", "Claude personal or work login required")
      ensure_that(status["configDirectory"] == env["CLAUDE_CONFIG_DIR"], "Claude account directory mismatch")
      help = checked(%w[claude --help], cwd, env: env)
      ensure_that(help.include?(effort) && help.include?("--json-schema"), "Unsupported Claude CLI")
    when "agy"
      # A model list alone cannot establish which Google account will run the turn.
      raise Blocked, "Antigravity account and login verification unavailable"
    else
      raise Blocked, "Unknown provider"
    end
  end

  def object_schema(fields)
    {type: "object", properties: fields, required: fields.keys, additionalProperties: false}
  end

  def schema(role)
    string = {type: "string"}
    fields = {"status" => {type: "string", enum: %w[done blocked failed]}, "summary" => string}
    case role
    when "reviewer"
      finding = object_schema("key" => string, "path" => string, "issue" => string,
                              "line" => {type: "integer"})
      fields.merge!("findings" => {type: "array", items: finding},
                    "reviewed_commits" => {type: "array", items: string},
                    "ponytail_commits" => {type: "array", items: string},
                    "ponytail_final" => {type: "boolean"},
                    "verdict" => {type: "string", enum: %w[approved request-changes]},
                    "coverage_gaps" => {type: "array", items: string})
    when "verifier"
      fields.merge!("sha" => string, "checks" => {type: "array", items: string},
                    "signatures" => {type: "array", items: string})
    when "acceptance"
      scenario = object_schema("scenario" => string, "observed" => string,
                               "result" => {type: "string", enum: %w[passed failed blocked]})
      fields.merge!("sha" => string, "app" => string, "scenarios" => {type: "array", items: scenario})
    end
    object_schema(fields)
  end

  def command(agent, role, schema_path, session = nil, edit_paths: [])
    policy(agent, role)
    ensure_that(!session || (role != "reviewer" && ID.match?(session)), "Reviewer must start fresh")
    provider, model, effort = agent.fetch_values("provider", "model", "effort")
    case provider
    when "codex"
      args = %w[codex]
      args += %w[-a never] if role == "reviewer"
      args << "exec"
      args += %w[-c approval_policy="never" --sandbox read-only --approvals-reviewer user --no-subagents --no-read-memories
                 --disable multi_agent_v2 --disable apps --disable hooks] if role == "reviewer"
      args += ["resume", session] if session
      args + ["--json", "--model", model, "--effort", effort, "--output-schema", schema_path, "-"]
    when "claude"
      args = ["claude", "-p", "--model", model, "--effort", effort, "--output-format", "json",
              "--json-schema", File.read(schema_path)]
      args += ["--resume", session] if session
      if role == "implementer" && !edit_paths.empty?
        args += ["--allowedTools", edit_paths.map { |path| "Edit(/#{path})" }.join(",")]
      end
      args
    when "agy"
      args = ["agy", "--model", model, "--input-format", "stream-json", "--output-format",
              "stream-json", "--json-schema", schema_path]
      args += ["--conversation", session] if session
      args
    end
  end

  def conversation(log, id)
    ensure_that(ID.match?(id), "Invalid conversation ID")
    ensure_that(!log["resume"] || log["resume"] == id, "Unexpected conversation")
    log["conversation"] = id
  end

  # The exec JSONL stream omits the effective model and permission profile.
  # Match the completed turn in the selected account's native session record.
  def codex_turn(home, id, message, cwd)
    files = Dir.glob(File.join(home, "sessions", "**", "rollout-*-#{id}.jsonl"))
    ensure_that(files.size == 1, "Codex turn metadata unavailable")
    meta = context = completion = nil
    File.foreach(files.first) do |line|
      event = JSON.parse(line)
      data = event["payload"]
      case event["type"]
      when "session_meta" then meta = data
      when "turn_context" then context = data
      when "event_msg" then completion = data if data["type"] == "task_complete"
      end
    end
    ensure_that(meta && meta["id"] == id && meta["source"] == "exec" && meta["model_provider"] == "openai" &&
                meta["account_scoped"] == true && meta["cwd"] == cwd && context && context["cwd"] == cwd &&
                completion && context["turn_id"] && context["turn_id"] == completion["turn_id"] &&
                completion["last_agent_message"] == message, "Codex turn identity mismatch")
    context
  end

  def parse_codex(agent, stdout, log, env, cwd)
    events = stdout.lines.map { |line| JSON.parse(line) }
    started = events.select { |e| e["type"] == "thread.started" }
    ensure_that(started.size == 1, "Codex thread identity missing")
    conversation(log, started.first["thread_id"])
    ensure_that(events.last["type"] == "turn.completed" &&
                events.count { |e| e["type"] == "turn.completed" } == 1 &&
                events.none? { |e| %w[error turn.failed].include?(e["type"]) }, "Codex turn incomplete")
    pending = {}
    message = nil
    events.each do |event|
      next unless %w[item.started item.updated item.completed].include?(event["type"])
      item = event.fetch("item")
      result = item["result"]
      ensure_that(item["type"] != "error" && !item["error"] &&
                  !%w[failed declined cancelled].include?(item["status"]) &&
                  !(result.is_a?(Hash) && (result["isError"] || result["is_error"] || result["error"])),
                  "Codex tool failed")
      if item["type"] == "command_execution" || item["type"].end_with?("_tool_call")
        id = [item["type"], item["id"]]
        unless event["type"] == "item.completed"
          ensure_that(!item["id"].to_s.empty?, "Codex tool unfinished")
          pending[id] = true
          next
        end
        pending.delete(id)
        ensure_that(item["status"] == "completed", "Codex tool unfinished")
      end
      next unless event["type"] == "item.completed"
      message = item["text"] if item["type"] == "agent_message"
      next unless item["type"] == "command_execution"
      ensure_that(item["exit_code"] == 0 && item["status"] == "completed" &&
                  !DENIAL.match?(item["aggregated_output"]), "Codex command failed or denied")
    end
    ensure_that(pending.empty?, "Codex tool unfinished")
    ensure_that(message, "Codex handoff missing")
    turn = codex_turn(env.fetch("CODEX_HOME"), log["conversation"], message, cwd)
    ensure_that(turn["model"] == agent["model"] && turn["effort"] == agent["effort"], "Codex model or effort mismatch")
    if log["role"] == "reviewer"
      profile = turn["permission_profile"]
      entries = profile.dig("file_system", "entries")
      ensure_that(turn["approval_policy"] == "never" && turn["approvals_reviewer"] == "user" &&
                  turn.dig("sandbox_policy", "type") == "read-only" && profile["type"] == "managed" &&
                  profile["network"] == "restricted" && profile.dig("file_system", "type") == "restricted" &&
                  !entries.empty? && entries.all? { |e| e["access"] == "read" }, "Reviewer policy mismatch")
    end
    JSON.parse(message)
  end

  def validate_output(role, output)
    fields = schema(role)[:required]
    ensure_that(output.is_a?(Hash) && fields.sort == output.keys.sort &&
                %w[done failed blocked].include?(output["status"]) &&
                !safe(output["summary"]).strip.empty?, "Invalid handoff")
    case role
    when "reviewer"
      ensure_that(%w[approved request-changes].include?(output["verdict"]) &&
                  [true, false].include?(output["ponytail_final"]) &&
                  %w[reviewed_commits ponytail_commits].all? { |key| output[key].is_a?(Array) &&
                    output[key].all? { |sha| SHA.match?(sha) } } &&
                  output["coverage_gaps"].is_a?(Array) && output["coverage_gaps"].all? { |gap| safe(gap) } &&
                  output["findings"].is_a?(Array), "Invalid review coverage")
      output["findings"].each do |finding|
        ensure_that(finding.keys.sort == %w[issue key line path] &&
                    /\A[\w.-]{1,80}\z/.match?(finding["key"]) &&
                    finding["line"].is_a?(Integer) && finding["line"].positive? &&
                    %w[key path issue].all? { |key| !safe(finding[key]).strip.empty? }, "Invalid finding")
      end
    when "verifier"
      ensure_that(SHA.match?(output["sha"]) && output["checks"].is_a?(Array) &&
                  output["checks"].all? { |label| safe(label) } && output["signatures"].is_a?(Array) &&
                  output["signatures"].all? { |sha| SHA.match?(sha) }, "Invalid verifier evidence")
    when "acceptance"
      ensure_that(SHA.match?(output["sha"]) && safe(output["app"]) && output["scenarios"].is_a?(Array),
                  "Invalid acceptance evidence")
      output["scenarios"].each do |scenario|
        ensure_that(scenario.keys.sort == %w[observed result scenario] &&
                    %w[passed failed blocked].include?(scenario["result"]) &&
                    !safe(scenario["scenario"]).empty? && !safe(scenario["observed"]).strip.empty?,
                    "Invalid acceptance scenario")
      end
    end
    output
  end

  def parse(agent, result, log, env: {}, cwd: nil, verified_shas: [])
    stdout, stderr, code = result
    ensure_that(code == 0 && !DENIAL.match?(stderr), "CLI failed or permission required")
    output = case agent.fetch("provider")
             when "codex"
               parse_codex(agent, stdout, log, env, cwd)
             when "claude"
               envelope = JSON.parse(stdout)
               conversation(log, envelope["session_id"])
               ensure_that(envelope["type"] == "result" && envelope["subtype"] == "success" &&
                           envelope["is_error"] == false && envelope["permission_denials"] == [],
                           "Claude error or permission outcome missing")
               ensure_that(envelope.fetch("modelUsage").keys == [agent["model"]], "Claude model mismatch")
               envelope.fetch("structured_output")
             when "agy"
               events = stdout.lines.map { |line| JSON.parse(line) }
               init = events.first.fetch("init")
               ensure_that(init["model"] == agent["model"] && init["permission_mode"] == "request-review",
                           "Antigravity model or permission mismatch")
               ensure_that(events.none? { |e| e["event"] == "error" } &&
                           events.count { |e| e["event"] == "result" } == 1, "Antigravity run incomplete")
               envelope = events.last.fetch("result")
               conversation(log, envelope["conversation_id"])
               ensure_that(envelope["status"] == "SUCCESS", "Antigravity run incomplete")
               envelope.fetch("structured_output")
             else
               raise Blocked, "Unknown provider"
             end
    # Shorten only whole matches known to Git. Keep credential prefixes and
    # unknown hashes intact for the normal secret check.
    if output["summary"].is_a?(String)
      output["summary"] = output["summary"].gsub(SECRET) do |match|
        SHA.match?(match) && verified_shas.include?(match) ? match[0, 12] : match
      end
    end
    validate_output(log["role"], output)
  rescue JSON::ParserError, KeyError, NoMethodError, TypeError, ArgumentError
    raise Blocked, "Invalid provider response"
  end
end
