require "digest"
require "fileutils"
require "optparse"
require "rbconfig"
require "securerandom"
require "tempfile"
require "uri"
require_relative "adapters"

class Workflow
  include Adapters

  ROOT = File.expand_path("orchestrate", ENV["XDG_STATE_HOME"] || File.join(Dir.home, ".local/state"))
  ROLES = %w[orchestrator implementer reviewer verifier acceptance]
  GRANTS = %w[edit check commit push draft acceptance]
  LABEL = /\A[\w.-]{1,60}\z/
  BRANCH = /\Afeature\/[a-zA-Z0-9][a-zA-Z0-9._\/-]*\z/
  BINDING = %w[id repo common worktree base branch account grants scope profile agents limit plan browser_profile]
  REX_ID = /\Asession:[a-z0-9-]+\z/

  def profile(path = File.join(__dir__, "profiles.json"), name: nil)
    config = JSON.parse(File.read(path))
    name ||= config.fetch("active")
    roles = config.fetch("profiles").fetch(name)
    limit = config.fetch("max_fix_rounds")
    ensure_that(roles.keys.sort == ROLES.sort && limit.is_a?(Integer) && limit >= 0, "Invalid profile")
    agents = roles.transform_values { |key| config.fetch("agents").fetch(key) }
    agents.each { |role, agent| policy(agent, role) }
    browser = JSON.parse(File.read(File.join(__dir__, "browser.json"))).fetch("profile")
    ensure_that(/\A[\w -]{1,60}\z/.match?(browser) && browser == browser.strip, "Invalid browser profile")
    {"profile" => name, "agents" => agents, "limit" => limit, "browser_profile" => browser}
  end

  def save(path, data)
    Tempfile.create(".checkpoint", File.dirname(path)) do |file|
      file.write(JSON.pretty_generate(data))
      file.fsync
      File.rename(file.path, path)
    end
  end

  def private_directory(path)
    stat = File.lstat(path)
    ensure_that(stat.directory? && stat.uid == Process.uid && (stat.mode & 077).zero?,
                "State directory must be private and owned")
  end

  def state_root(repo, path = ROOT)
    parent = path
    parent = File.dirname(parent) until File.exist?(parent) || File.symlink?(parent)
    root = File.expand_path(path.delete_prefix(parent).delete_prefix("/"), File.realpath(parent))
    ensure_that(root != repo && !root.start_with?("#{repo}/"), "State must be outside the repository")
    FileUtils.mkdir_p(path, mode: 0700)
    root = File.realpath(path)
    private_directory(root)
    root
  end

  def digest(data)
    Digest::SHA256.hexdigest(JSON.generate(data))
  end

  def authorize(state, grant)
    ensure_that(state["grants"].is_a?(Array) && state["grants"].include?(grant), "#{grant} grant required")
    ensure_that(state["binding"] == digest(state.slice(*BINDING)), "Approved scope changed")
    validate_scope(state)
  end

  def validate_scope(state)
    grants, scope = state.fetch_values("grants", "scope")
    ensure_that(grants.uniq == grants && (grants - GRANTS).empty? && grants.include?("edit") &&
                (!grants.include?("push") || grants.include?("commit")) &&
                (!grants.include?("draft") || grants.include?("push")) &&
                (!grants.include?("acceptance") || grants.include?("commit")), "Invalid grants")
    ensure_that((scope.keys - %w[checks port scenarios publication edit_paths]).empty? &&
                (1024..65535).cover?(scope["port"]) && scope["port"].is_a?(Integer), "Invalid isolated resources")
    paths = scope.fetch("edit_paths", [])
    ensure_that(paths.is_a?(Array) && paths.uniq == paths && paths.all? do |path|
      safe(path).split("/", -1).all? { |part| /\A[\w-][\w.-]*\z/.match?(part) } && !path.empty?
    end, "Invalid approved edit paths")
    checks = scope.fetch("checks")
    ensure_that(checks.is_a?(Hash) && grants.include?("check") == !checks.empty? &&
                (!grants.include?("commit") || !checks.empty?), "Explicit check grant and approved commands required")
    checks.each do |label, check|
      ensure_that(check.is_a?(Hash) && check.keys.sort == %w[argv effects] &&
                  !safe(check["effects"]).strip.empty?, "Check side effects require explicit approval")
      argv = check["argv"]
      ensure_that(LABEL.match?(label) && argv.is_a?(Array) && !argv.empty? &&
                  argv.all? { |arg| !safe(arg).empty? && !arg.include?("\0") } &&
                  !%w[git gh sh bash zsh fish env sudo ssh curl].include?(File.basename(argv.first)),
                  "Invalid approved check")
    end
    scenarios = scope.fetch("scenarios")
    ensure_that(scenarios.is_a?(Array) && scenarios.uniq == scenarios &&
                scenarios.all? { |s| !safe(s).strip.empty? } &&
                grants.include?("acceptance") == !scenarios.empty?, "Explicit acceptance grant and scenarios required")
    publication = scope["publication"]
    ensure_that(grants.include?("push") == !publication.nil?, "Publication scope required")
    return unless publication
    ensure_that(publication.keys.sort == %w[base remote repo] &&
                /\A[\w.-]+\/[\w.-]+\z/.match?(publication["repo"]) && LABEL.match?(publication["remote"]) &&
                publication["remote"] !~ /\A-/ && publication["base"] != state["branch"] &&
                /\A[a-zA-Z0-9][\w.\/-]*\z/.match?(publication["base"]), "Invalid publication scope")
  end

  def resources(state, temp)
    port = state["scope"]["port"].to_s
    {"PORT" => port, "ORCHESTRATE_APP" => "http://127.0.0.1:#{port}",
     "ORCHESTRATE_DATABASE" => "orchestrate_#{state['id']}", "TMPDIR" => temp}
  end

  def verify_server(state, pid)
    ensure_that(/\A[1-9]\d*\z/.match?(pid), "Acceptance requires the owned server PID")
    cwd = state["worktree"]
    port = state["scope"]["port"]
    listeners = checked(%W[lsof -nP -iTCP:#{port} -sTCP:LISTEN -Fpun], cwd).lines.map(&:chomp)
    ensure_that(listeners.grep(/\Ap/) == ["p#{pid}"] && listeners.grep(/\Au/) == ["u#{Process.uid}"] &&
                listeners.grep(/\An/) == ["n127.0.0.1:#{port}"], "Isolated listener mismatch")
    directory = checked(%W[lsof -a -p #{pid} -d cwd -Fn], cwd).lines.map(&:chomp)
    ensure_that(directory.grep(/\An/) == ["n#{cwd}"], "Server worktree mismatch")
  end

  def browser_profile(state)
    inventory = JSON.parse(checked(%w[ardia tabs --json], state["worktree"]))
    matches = inventory.fetch("profiles").select { |p| p["name"] == state["browser_profile"] }
    id = matches.first&.dig("id")
    ensure_that(matches.size == 1 && /\Ap-[\w-]+\z/.match?(id), "Missing or ambiguous Ardia profile")
    id
  end

  def browse(state, *args)
    session = state["browser"]["session"]
    response = JSON.parse(checked(["ardia", "browse", "--session", session, "--json", *args], state["worktree"]))
    ensure_that(response["success"] == true && !response["error"], "Ardia command failed")
    response.fetch("data")
  end

  def owned_tab(state, check_origin: true)
    browser = state["browser"]
    ensure_that(browser_profile(state) == browser["profile_id"], "Ardia profile changed")
    tabs = browse(state, "tab", "list").fetch("tabs").select { |t| t["openedBySession"] == true }
    return if tabs.empty?
    tab = tabs.first
    inventory = JSON.parse(checked(%w[ardia tabs --flat --json], state["worktree"]))
    entry = inventory.find { |t| t["id"] == tab["appTabId"] && t["profile"] == browser["profile_id"] }
    ensure_that(tabs.size == 1 && tab["openedBy"] == browser["session"] &&
                tab["label"] == browser["session"] && /\At\d+\z/.match?(tab["tabId"]) &&
                (!browser["tab"] || browser["tab"] == tab["tabId"]) &&
                entry,
                "Ardia tab ownership mismatch")
    if check_origin
      app = resources(state, "")["ORCHESTRATE_APP"]
      ensure_that([tab, entry].all? do |source|
        url = URI.parse(source["url"].to_s)
        url.is_a?(URI::HTTP) && !url.userinfo && url.origin == app
      end, "Ardia tab origin mismatch")
    end
    tab["tabId"]
  rescue URI::InvalidURIError
    raise Blocked, "Ardia tab origin mismatch"
  end

  def open_browser(folder, state, attempt)
    authorize(state, "acceptance")
    profile = browser_profile(state)
    session = "orchestrate-#{state['id']}-#{attempt['number']}"
    lease = File.join(File.dirname(folder), "ardia-#{profile}.lock")
    state["browser"] = {"profile_id" => profile, "session" => session, "lease" => lease}
    state["status"] = "opening browser"
    save("#{folder}/state.json", state)
    # A lease survives interruption. Ardia sessions share cookies within a profile.
    begin
      File.write(lease, session, mode: "wx")
    rescue Errno::EEXIST
      state.delete("browser")
      state["status"] = "ready"
      attempt.merge!("status" => "blocked", "reason" => "Ardia profile already in use")
      save("#{folder}/state.json", state)
      raise Blocked, attempt["reason"]
    end
    browse(state, "tab", "new", "--profile", state["browser_profile"], "--background",
           "--label", session, resources(state, "")["ORCHESTRATE_APP"])
    tab = owned_tab(state)
    ensure_that(tab, "Ardia did not confirm the new tab")
    state["browser"]["tab"] = tab
    attempt["browser"] = state["browser"].slice("profile_id", "session", "tab")
    save("#{folder}/state.json", state)
  end

  def close_browser(state)
    authorize(state, "acceptance")
    browser = state.fetch("browser")
    ensure_that(browser["session"] == "orchestrate-#{state['id']}-#{state['attempts'].last['number']}" &&
                File.read(browser["lease"]) == browser["session"], "Ardia lease mismatch")
    tab = owned_tab(state, check_origin: false)
    browse(state, "tab", "close", tab) if tab
    ensure_that(!owned_tab(state, check_origin: false), "Ardia tab still open")
    browse(state, "close")
    File.unlink(browser["lease"])
    state.delete("browser")
  end

  def git(cwd, *args)
    checked(["git", *args], cwd)
  end

  def common(cwd)
    File.realpath(git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir"))
  end

  def invalidate(state)
    state.delete("signed")
    %w[verifier reviewer acceptance].each { |role| state.delete(role) }
    state["checks"] = []
    state["ci"] = "pending"
  end

  def head(state, clean: false)
    cwd = state.fetch("worktree")
    ensure_that(File.realpath(cwd) == cwd && git(cwd, "rev-parse", "--show-toplevel") == cwd &&
                git(cwd, "branch", "--show-current") == state["branch"] &&
                common(cwd) == state["common"], "Worktree identity changed")
    sha = git(cwd, "rev-parse", "HEAD")
    git(cwd, "merge-base", "--is-ancestor", state["base"], sha)
    invalidate(state) if state["signed"] && state["signed"] != sha
    if clean && !git(cwd, "status", "--porcelain", "--untracked-files=all").empty?
      invalidate(state)
      raise Blocked, "Dirty candidate"
    end
    sha
  end

  def candidate(state, expected, stage)
    authorize(state, "commit")
    sha = head(state, clean: true)
    ensure_that(sha == expected && sha != state["base"], "Candidate SHA mismatch")
    cwd = state["worktree"]
    commits = git(cwd, "rev-list", "--reverse", "#{state['base']}..#{sha}").split
    ensure_that(!commits.empty?, "No candidate commits")
    commits.each { |commit| git(cwd, "verify-commit", commit) }
    state["signed"] = sha
    return commits if stage == "check"
    checks = state["scope"]["checks"]
    ensure_that(!checks.empty? && checks.all? do |label, check|
      latest = state["checks"].reverse.find { |c| c["label"] == label }
      latest && latest["sha"] == sha && latest["exit"] == 0 && latest["clean_before"] == true &&
        latest["clean_after"] == true && latest["command_hash"] == digest(check)
    end, "Latest required checks must pass on the clean candidate")
    return commits if stage == "verifier"
    ensure_that(state["verifier"] == sha, "Candidate verification required")
    return commits if %w[reviewer push draft].include?(stage)
    ensure_that(review_complete?(state, sha), "Complete review and finding dispositions required")
    return commits if stage == "acceptance"
    ensure_that(!state["grants"].include?("acceptance") || state["acceptance"] == sha,
                "Acceptance required")
    commits
  end

  def review_complete?(state, sha)
    review = state["attempts"].reverse.find { |a| a["role"] == "reviewer" && a["sha"] == sha }
    return false unless state["reviewer"] == sha && review && review["status"] == "done"
    deferred = review.fetch("deferred_to_acceptance", [])
    return false unless deferred.empty? || (state["grants"].include?("acceptance") &&
                                            !state["scope"]["scenarios"].empty?)
    (review["coverage_gaps"] - deferred).empty? && review["findings"].all? do |finding|
      decision = disposition(state, finding)
      decision && (decision["decision"] == "reject" ||
        (decision["sha"] == sha && decision["decision"] == "resolved"))
    end
  end

  def defer_acceptance(state, sha, gap)
    authorize(state, "acceptance")
    candidate(state, sha, "reviewer")
    review = state["attempts"].reverse.find { |a| a["role"] == "reviewer" && a["sha"] == sha }
    ensure_that(state["reviewer"] == sha && review && review["status"] == "done" &&
                review["coverage_gaps"].include?(gap), "Unknown current review gap")
    review["deferred_to_acceptance"] ||= []
    review["deferred_to_acceptance"] |= [gap]
    0
  end

  def integration(state)
    return "pending" unless state["status"] == "ready" && state["signed"]
    sha = head(state, clean: true)
    return "pending" unless state["signed"] == sha && state["reviewer"] == sha
    return "changes_requested" unless review_complete?(state, sha)
    return "acceptance_pending" if state["grants"].include?("acceptance") && state["acceptance"] != sha
    candidate(state, sha, "ci")
    ci = state["ci"]
    return "ci_pending" unless ci.is_a?(Hash) && ci["sha"] == sha
    return "blocked" if %w[blocked failed].include?(ci["status"])
    return "ci_pending" unless ci["status"] == "passed"
    return "ci_pending" unless state["grants"].include?("push") && state.dig("push", "sha") == sha
    "ready"
  rescue Blocked
    "blocked"
  end

  def check(folder, state, label, sha, *extra)
    authorize(state, "check")
    check = state["scope"]["checks"][label]
    ensure_that(extra.empty? && check && SHA.match?(sha), "Expected an approved check label and exact SHA")
    argv = check["argv"]
    cwd = state["worktree"]
    if state["grants"].include?("commit")
      candidate(state, sha, "check")
    else
      ensure_that(head(state, clean: true) == sha, "Check SHA mismatch")
    end
    temp = Dir.mktmpdir("check-", folder)
    env = resources(state, temp).merge("PATH" => ENV.fetch("PATH"), "HOME" => temp)
    evidence = {"label" => label, "sha" => sha, "command_hash" => digest(check),
                "clean_before" => true, "clean_after" => false, "exit" => nil}
    state["checks"] << evidence
    %w[verifier reviewer acceptance].each { |key| state.delete(key) }
    state["ci"] = "pending"
    state["status"] = "checking"
    save("#{folder}/state.json", state)
    code = call(argv, cwd, env: env, isolated: true).last
    ensure_that(code.is_a?(Integer), "Unknown check outcome")
    ensure_that(head(state, clean: true) == sha, "HEAD changed during check")
    evidence.merge!("clean_after" => true, "exit" => code)
    state["status"] = "ready"
    puts JSON.generate(evidence)
    code
  end

  def disposition(state, finding)
    decision = state["decisions"][finding["key"]]
    decision if decision && decision["subject"] == finding.slice("path", "issue")
  end

  def decide(state, key, decision, reason)
    authorize(state, "edit")
    review = state["attempts"].reverse.find { |a| a["role"] == "reviewer" && a["status"] == "done" }
    finding = review && review["findings"].find { |f| f["key"] == key }
    ensure_that(finding, "Unknown finding")
    candidate(state, review["sha"], "reviewer")
    ensure_that(state["reviewer"] == review["sha"] && %w[fix reject clarify resolved].include?(decision) &&
                !safe(reason).strip.empty?, "Invalid disposition")
    state["decisions"][key] = {"decision" => decision, "reason" => reason, "sha" => review["sha"],
                                "subject" => finding.slice("path", "issue")}
    state.delete("acceptance")
    state["ci"] = "pending"
    0
  end

  def destination(state)
    authorize(state, "push")
    target = state["scope"].fetch("publication")
    cwd = state["worktree"]
    repo, remote = target.fetch_values("repo", "remote")
    urls = [git(cwd, "remote", "get-url", "--all", remote),
            git(cwd, "remote", "get-url", "--all", "--push", remote)]
    ensure_that(urls.uniq.size == 1 && /\A(?:https:\/\/github\.com\/|git@github\.com:)#{Regexp.escape(repo)}(?:\.git)?\z/.match?(urls.first),
                "Publication remote mismatch")
    ensure_that(git(cwd, "check-ref-format", "--branch", target["base"]) == target["base"],
                "Invalid PR base branch")
    target
  end

  def remote_head(state, target, branch)
    ref = "refs/heads/#{branch}"
    result = git(state["worktree"], "ls-remote", "--refs", target["remote"], ref)
    return if result.empty?
    sha, name, extra = result.split
    ensure_that(SHA.match?(sha) && name == ref && !extra, "Ambiguous remote branch")
    sha
  end

  def draft(state, target, sha)
    branch = state["branch"]
    fields = "number,headRefName,headRefOid,baseRefName,isCrossRepository,isDraft,state,url"
    prs = JSON.parse(checked(%W[gh pr list --repo #{target['repo']} --head #{branch} --state open --json #{fields}],
                             state["worktree"]))
    return if prs.empty?
    pr = prs.first
    ensure_that(prs.size == 1 && pr["headRefOid"] == sha && pr["headRefName"] == branch &&
                pr["baseRefName"] == target["base"] && pr["isCrossRepository"] == false &&
                pr["state"] == "OPEN" && pr["isDraft"] == true && pr["number"].is_a?(Integer) &&
                pr["url"] == "https://github.com/#{target['repo']}/pull/#{pr['number']}", "Draft PR identity mismatch")
    pr.slice("number", "url")
  end

  # The orchestrator runs the approved Git or GitHub command once. Recovery is read-only.
  def prepare(folder, state, kind, sha)
    ensure_that(%w[commit push draft].include?(kind), "Invalid operation")
    authorize(state, kind)
    ensure_that(SHA.match?(sha) && head(state) == sha, "Operation SHA mismatch")
    intent = {"kind" => kind, "sha" => sha, "repo" => state["repo"], "branch" => state["branch"]}
    if kind == "commit"
      invalidate(state)
    else
      candidate(state, sha, kind)
      target = destination(state)
      intent["target"] = target
      ensure_that(remote_head(state, target, target["base"]) == state["base"], "Remote base mismatch")
      previous = remote_head(state, target, state["branch"])
      if kind == "push"
        ensure_that(previous.nil? || state.dig("push", "sha") == previous, "Unexpected remote feature branch")
        ensure_that(previous != sha, "Candidate already published")
        intent["previous"] = previous
      else
        ensure_that(previous == sha && state.dig("push", "sha") == sha, "Confirmed push required")
        ensure_that(!draft(state, target, sha), "Draft already exists")
      end
    end
    state["status"] = "publishing"
    state["intent"] = intent
    save("#{folder}/state.json", state)
    puts JSON.generate(intent)
    0
  end

  def reconcile(state)
    intent = state.fetch("intent")
    kind, sha = intent.fetch_values("kind", "sha")
    authorize(state, kind)
    ensure_that(intent["repo"] == state["repo"] && intent["branch"] == state["branch"], "Operation identity mismatch")
    if kind == "commit"
      current = head(state)
      ensure_that(current != sha && git(state["worktree"], "rev-parse", "#{current}^") == sha,
                  "Commit outcome unknown")
      git(state["worktree"], "verify-commit", current)
      intent["result"] = current
    else
      candidate(state, sha, kind)
      target = destination(state)
      ensure_that(target == intent["target"] && remote_head(state, target, target["base"]) == state["base"] &&
                  remote_head(state, target, state["branch"]) == sha, "Publication outcome unknown")
      if kind == "draft"
        pr = draft(state, target, sha)
        ensure_that(pr, "Draft outcome unknown")
        intent.merge!(pr)
      elsif state["draft"]
        pr = draft(state, target, sha)
        ensure_that(pr && pr == state["draft"].slice("number", "url"), "Draft PR identity mismatch")
        state["draft"] = state["draft"].merge("sha" => sha)
      end
      state[kind] = intent
    end
    state["operations"] << state.delete("intent")
    state["status"] = "ready"
    puts JSON.generate(intent)
    0
  end

  def ci(state)
    authorize(state, "push")
    sha = state.dig("push", "sha")
    candidate(state, sha, "ci")
    target = destination(state)
    ensure_that(remote_head(state, target, target["base"]) == state["base"] &&
                remote_head(state, target, state["branch"]) == sha, "Published SHA mismatch")
    repo = target["repo"]
    cwd = state["worktree"]
    runs = JSON.parse(checked(%W[gh run list --repo #{repo} --commit #{sha} --limit 100
                                 --json headSha,status,conclusion,databaseId], cwd))
    ensure_that(runs.all? { |r| r["headSha"] == sha }, "CI SHA mismatch")
    evidence = {"sha" => sha, "runs" => runs, "status" => "pending"}
    if runs.any? { |r| r["status"] == "completed" && r["conclusion"] != "success" }
      evidence["status"] = "failed"
    elsif !runs.empty? && runs.size < 100 && runs.all? { |r| r["status"] == "completed" && r["conclusion"] == "success" }
      evidence["status"] = "passed"
    end
    if state["grants"].include?("draft")
      pr = draft(state, target, sha)
      ensure_that(pr && pr["number"] == state.dig("draft", "number"), "Unconfirmed PR")
      checks = JSON.parse(checked(%W[gh pr view #{pr['number']} --repo #{repo} --json headRefOid,statusCheckRollup], cwd))
      ensure_that(checks["headRefOid"] == sha, "PR head mismatch")
      rollup = checks.fetch("statusCheckRollup")
      if evidence["status"] == "passed" && (rollup.empty? || rollup.any? { |c| (c["conclusion"] || c["state"]) != "SUCCESS" })
        evidence["status"] = "blocked"
      end
      evidence["pr"] = pr["number"]
    end
    candidate(state, sha, "ci")
    state["ci"] = evidence
    puts JSON.generate(evidence)
    evidence["status"] == "passed" ? 0 : 1
  end

  def start(args)
    opts = {account: "personal"}
    OptionParser.new do |parser|
      %i[plan base branch grants scope].each { |key| parser.on("--#{key} VALUE") { |value| opts[key] = value } }
      parser.on("--account ACCOUNT", %w[personal work]) { |value| opts[:account] = value }
    end.parse!(args)
    plan, base, branch, grants, scope = opts.fetch_values(:plan, :base, :branch, :grants, :scope)
    repo = File.realpath(git(".", "rev-parse", "--show-toplevel"))
    ensure_that(SHA.match?(base) && git(repo, "rev-parse", "--verify", "#{base}^{commit}") == base,
                "Use the full approved base SHA")
    ensure_that(BRANCH.match?(branch) && git(repo, "check-ref-format", "--branch", branch) == branch,
                "Use a new feature/ branch")
    plan = safe(File.read(plan).strip)
    ensure_that(!plan.empty? && args.empty?, "Invalid plan or arguments")
    id = SecureRandom.hex(16)
    worktree = "#{repo}__worktrees/#{branch.tr('/', '-')}"
    state = profile.merge("id" => id, "account" => opts[:account], "repo" => repo, "common" => common(repo),
                          "worktree" => worktree, "base" => base, "branch" => safe(branch),
                          "grants" => grants.split(",", -1), "plan" => plan, "scope" => JSON.parse(File.read(scope)),
                          "attempts" => [], "operations" => [], "decisions" => {}, "checks" => [],
                          "ci" => "pending", "status" => "preflight")
    validate_scope(state)
    state["binding"] = digest(state.slice(*BINDING))
    folder = File.join(state_root(repo), id)
    Dir.mkdir(folder, 0700)
    puts id
    save("#{folder}/state.json", state)
    setup(folder, state)
  end

  def require_skills(state, role)
    root = File.join(Dir.home, ".agents/skills")
    required = case role
               when "orchestrator" then %w[orchestrate rex worktrunk]
               when "reviewer" then %w[pr-review writing-voice ponytail ponytail-review]
               when "acceptance" then %w[ardia]
               else []
               end
    required.each do |skill|
      paths = ["#{root}/#{skill}/SKILL.md"]
      if skill == "worktrunk"
        paths << File.join(Dir.home, ".local/share/mise/installs/worktrunk/latest/.mise-packslip/repo/skills/worktrunk/SKILL.md")
      elsif skill.start_with?("ponytail")
        home = environment(state["account"], "")["CODEX_HOME"]
        paths.concat(Dir.glob("#{home}/plugins/cache/ponytail/ponytail/*/skills/#{skill}/SKILL.md"))
      end
      ensure_that(paths.any? { |path| File.file?(path) && File.readable?(path) }, "Missing required skill #{skill}")
    end
  end

  def setup(folder, state)
    authorize(state, "edit")
    repo, base, branch, cwd = state.fetch_values("repo", "base", "branch", "worktree")
    ensure_that(common(repo) == state["common"], "Source repository changed")
    if state["status"] == "preflight"
      ensure_that(git(repo, "status", "--porcelain").empty? && git(repo, "branch", "--list", branch).empty? &&
                  !File.exist?(cwd) && !File.symlink?(cwd) && !File.symlink?(File.dirname(cwd)),
                  "Dirty source or existing branch or path")
      require_skills(state, "orchestrator")
      env = environment(state["account"], folder)
      %w[orchestrator implementer].each { |role| preflight(state["agents"][role], repo, env) }
      state["status"] = "creating worktree"
      save("#{folder}/state.json", state)
      stdout, _, code = call(%W[wt switch --create --base #{base} --path #{cwd} --no-hooks --no-cd --format json #{branch}], repo)
      result = JSON.parse(stdout)
      state["wt"] = result.slice("created_branch", "branch", "path").merge("exit" => code)
      save("#{folder}/state.json", state)
      ensure_that(code == 0, "Worktrunk outcome needs reconciliation")
    end
    if state["status"] == "creating worktree"
      result = state["wt"]
      ensure_that(!result || (result["created_branch"] == true && result["branch"] == branch &&
                  result["path"] == cwd), "Worktrunk identity mismatch")
      ensure_that(head(state, clean: true) == base, "Unexpected worktree base")
      state["status"] = "creating session"
      save("#{folder}/state.json", state)
      stdout, _, code = call(%W[rex new orchestrate-#{state['id']} --cwd #{cwd} --window status --json --shell=none -- /usr/bin/true], cwd)
      state["session"] = JSON.parse(stdout).fetch("session_id")
      save("#{folder}/state.json", state)
      ensure_that(code == 0, "Rex outcome needs reconciliation")
    end
    ensure_that(head(state, clean: true) == base, "Unexpected worktree base")
    sessions = JSON.parse(checked(%w[rex ls --json --autostart=false], cwd)).fetch("sessions")
    matches = sessions.select { |s| s["label"] == "orchestrate-#{state['id']}" }
    id = matches.first&.dig("session_id")
    ensure_that(matches.size == 1 && REX_ID.match?(id) && (!state["session"] || id == state["session"]),
                "Rex session identity mismatch")
    state.merge!("session" => id, "status" => "ready")
    state["session_binding"] = digest([state["binding"], id])
    save("#{folder}/state.json", state)
    0
  end

  def gate(state, attempt)
    role = attempt.fetch("role")
    ensure_that(ROLES.drop(1).include?(role), "Invalid worker role")
    authorize(state, role == "acceptance" ? "acceptance" : "edit")
    policy(state["agents"].fetch(role), role)
    ensure_that(role != "reviewer" || !attempt["resume"], "Reviewer must start fresh")
    ensure_that(role != "reviewer" || !attempt["task"], "Reviewer receives only the approved plan and pinned range")
    ensure_that(head(state) == attempt["sha"], "HEAD changed during dispatch")
    if role == "implementer"
      round = state["attempts"].count { |a| a["role"] == role && a["number"] < attempt["number"] && !a["pre_dispatch"] }
      ensure_that(round <= state["limit"] && attempt["round"] == round, "Fix limit reached")
    elsif role != "verifier" || state["grants"].include?("commit")
      commits = candidate(state, attempt["sha"], role)
      verify_server(state, attempt["server"]) if role == "acceptance"
      return commits
    end
    []
  end

  def launch(folder, state, args)
    ensure_that(state["status"] == "ready", "Reconcile unfinished dispatch first")
    options = {}
    OptionParser.new do |parser|
      parser.on("--resume") { options[:resume] = true }
      parser.on("--server PID") { |pid| options[:server] = pid }
      parser.on("--allow-ardia-skill") { options[:ardia] = true }
      parser.on("--task FILE") { |path| options[:task] = safe(File.read(path)) }
    end.parse!(args)
    role = args.shift
    ensure_that(ROLES.drop(1).include?(role) && args.empty?, "Invalid role or arguments")
    authorize(state, role == "acceptance" ? "acceptance" : "edit")
    previous = state["attempts"].select { |a| a["role"] == role }
    last = previous.last || {}
    session = last["conversation"] || last["resume"]
    ensure_that(role != "reviewer", "Reviewer must start fresh") if options[:resume]
    ensure_that(session, "No resumable conversation") if options[:resume]
    number = state["attempts"].size + 1
    attempt = {"number" => number, "role" => role, "sha" => head(state), "status" => "dispatching"}
    ensure_that(role == "acceptance" || !options[:server], "Server PID is for acceptance only")
    ensure_that(!options[:ardia] || (role == "acceptance" && state["agents"][role]["provider"] == "claude"),
                "Ardia skill permission is for Claude acceptance only")
    attempt["server"] = options[:server] if role == "acceptance"
    attempt["resume"] = session if options[:resume]
    attempt["task"] = options[:task] if options[:task]
    if role == "implementer"
      attempt["round"] = previous.count { |a| !a["pre_dispatch"] }
      ensure_that(attempt["round"].zero? || !options[:task].to_s.strip.empty?, "Provide assigned fixes")
    end
    gate(state, attempt)
    require_skills(state, role)
    agent = state["agents"][role]
    temp = "#{folder}/#{number}"
    Dir.mkdir(temp, 0700) unless File.exist?(temp)
    private_directory(temp)
    preflight(agent, state["worktree"], environment(state["account"], temp))
    ensure_that(REX_ID.match?(state["session"]) &&
                state["session_binding"] == digest([state["binding"], state["session"]]), "Missing owned Rex session")
    attempt["path"] = ENV.fetch("PATH").split(File::PATH_SEPARATOR).select { |dir| dir.start_with?("/") }.join(File::PATH_SEPARATOR)
    state["attempts"] << attempt
    invalidate(state) if role == "implementer"
    state.delete(role)
    state.delete("reviewer") if role == "verifier"
    state.delete("acceptance") if %w[reviewer verifier].include?(role)
    state["ci"] = "pending"
    open_browser(folder, state, attempt) if role == "acceptance"
    state["status"] = "dispatching"
    save("#{folder}/state.json", state)
    state_home = File.dirname(File.dirname(File.realpath(folder)))
    args = %W[rex run -s #{state['session']} --cwd #{state['worktree']} --label #{role}-#{number} --json --wait
              --env XDG_STATE_HOME=#{state_home} --env PATH=#{attempt['path']}
              --shell=none -- #{RbConfig.ruby} #{__FILE__} worker #{folder} #{number}]
    args << "--allow-ardia-skill" if options[:ardia]
    stdout, _, code = call(args, state["worktree"])
    attempt["block"] = JSON.parse(stdout).fetch("block_ids").first
    attempt["exit"] = code
    save("#{folder}/state.json", state)
    finish(folder, state)
  end

  def worker(folder, state, number, permission = nil)
    attempt = state["attempts"].last
    ensure_that(state["status"] == "dispatching" && attempt["number"].to_s == number, "Stale worker")
    role = attempt["role"]
    temp = "#{folder}/#{number}"
    private_directory(temp)
    File.write("#{temp}/started", Process.pid.to_s, mode: "wx")
    log = attempt.slice("role", "number", "sha", "resume").merge("pre_dispatch" => true)
    begin
      commits = gate(state, attempt)
      require_skills(state, role)
      agent = state["agents"][role]
      env = environment(state["account"], temp).merge(resources(state, temp), "PATH" => attempt.fetch("path"))
      if role == "acceptance"
        browser = state.fetch("browser")
        ensure_that(owned_tab(state) == browser.fetch("tab"), "Missing owned Ardia tab")
        env["AGENT_BROWSER_SESSION"] = browser["session"]
      end
      preflight(agent, state["worktree"], env)
      instructions = File.read(File.join(__dir__, "roles.md")).split("## #{role}\n").fetch(1).split("\n## ").first
      prompt = <<~PROMPT
        Role: #{role}
        #{instructions}
        Approved plan:
        #{state['plan']}
        Branch: #{state['branch']}  Base: #{state['base']}  HEAD: #{attempt['sha']}
        Approved edit paths: #{state['scope']['edit_paths'].to_json}
        Approved checks: #{state['scope']['checks'].to_json}
        Each command_hash is SHA-256 of the compact JSON check definition, including effects.
        Latest check evidence: #{state['checks'].reverse.uniq { |c| c['label'] }.to_json}
        Confirmed draft: #{(state['draft'] if state.dig('draft', 'sha') == attempt['sha']).to_json}
        Isolated app: #{env['ORCHESTRATE_APP']}  Database: #{env['ORCHESTRATE_DATABASE']}
        Acceptance scenarios: #{state['scope']['scenarios'].to_json}
        Owned browser: #{attempt['browser'].to_json}  Profile: #{state['browser_profile']}
        Publication: #{state['scope']['publication'].to_json}
        Read applicable AGENTS.md and repository instructions. Stop for permission requests,
        scope changes or sensitive operations. Never publish, commit, change credentials,
        or touch unrelated resources. No secrets in the handoff. Return the requested
        structured result. Use status blocked for missing permissions or prerequisites.
        #{attempt['task']}
      PROMPT
      path = "#{temp}/schema.json"
      save(path, schema(role))
      edits = []
      if role == "implementer" && agent["provider"] == "claude"
        edits = state["scope"].fetch("edit_paths", []).map do |relative|
          file = File.join(state["worktree"], relative)
          ensure_that(!File.symlink?(file) && File.realdirpath(file) == file &&
                      (!File.exist?(file) || File.file?(file)), "Unsafe approved edit path")
          file
        end
      end
      args = command(agent, role, path, attempt["resume"], edit_paths: edits)
      if permission
        ensure_that(permission == "--allow-ardia-skill" && role == "acceptance" && agent["provider"] == "claude",
                    "Ardia skill permission is for Claude acceptance only")
        args += ["--allowedTools", "Skill(ardia)"]
      end
      prompt = JSON.generate(event: "user", message: {content: prompt}) + "\n" if agent["provider"] == "agy"
      log.delete("pre_dispatch")
      result = call(args, state["worktree"], input: prompt, env: env)
      log["cli_exit"] = result.last
      output = parse(agent, result, log, env: env, cwd: state["worktree"],
                     verified_shas: [state["base"], attempt["sha"], *commits])
      log["output"] = output
      log["status"] = output["status"]
    rescue Adapters::Blocked => error
      log.merge!("status" => "blocked", "reason" => error.message)
    rescue StandardError
      log.merge!("status" => "failed", "reason" => "Invalid CLI response or launch failure")
    end
    save("#{temp}/result.json", log)
    log["status"] == "done" ? 0 : 1
  end

  def evidence(state, attempt, output)
    role = attempt["role"]
    commits = gate(state, attempt)
    validate_output(role, output)
    ensure_that(output["status"] == "done", "Incomplete handoff")
    sha = attempt["sha"]
    case role
    when "verifier"
      ensure_that(output["sha"] == sha && output["checks"].sort == state["scope"]["checks"].keys.sort &&
                  output["signatures"] == commits, "Verifier evidence mismatch")
    when "reviewer"
      ensure_that(output["reviewed_commits"] == commits && output["ponytail_commits"] == commits &&
                  output["ponytail_final"] == true, "Incomplete review coverage")
      keys = output["findings"].map { |f| f["key"] }
      ensure_that(keys.uniq == keys && (output["verdict"] == "approved") == keys.empty?,
                  "Inconsistent review verdict or findings")
      output["findings"].each do |finding|
        prior = disposition(state, finding)
        finding["prior_rejection"] = prior if prior && prior["decision"] == "reject"
      end
    when "acceptance"
      scenarios = output["scenarios"]
      ensure_that(output["sha"] == sha && output["app"] == resources(state, "")["ORCHESTRATE_APP"] &&
                  owned_tab(state) == state["browser"]["tab"] &&
                  scenarios.map { |s| s["scenario"] } == state["scope"]["scenarios"] &&
                  scenarios.all? { |s| s["result"] == "passed" }, "Acceptance evidence mismatch")
    end
    state[role] = sha if role != "implementer" && state["signed"] == sha
  end

  def finish(folder, state)
    attempt = state["attempts"].last
    path = "#{folder}/#{attempt['number']}/result.json"
    ensure_that(File.file?(path), "Dispatch unresolved. Inspect the owned Rex block before retrying")
    log = JSON.parse(File.read(path))
    begin
      ensure_that(log.slice("role", "number", "sha", "resume") == attempt.slice("role", "number", "sha", "resume"),
                  "Worker identity mismatch")
      ensure_that(%w[done blocked failed].include?(log["status"]), "Invalid worker outcome")
      conversation(attempt, log["conversation"]) if log["conversation"]
      attempt["cli_exit"] = log["cli_exit"]
      if log["status"] == "done"
        ensure_that(attempt["exit"] == 0 && log["cli_exit"] == 0 && attempt["conversation"] &&
                    /\Ablock:[a-z0-9-]+\z/.match?(attempt["block"]), "Unknown or failed execution outcome")
        evidence(state, attempt, log.fetch("output"))
        attempt.merge!(log["output"])
      else
        attempt["status"] = log["status"]
        if log["pre_dispatch"] == true && attempt["exit"] == 1 && !log["conversation"] && !log.key?("cli_exit")
          attempt["pre_dispatch"] = true
        end
        attempt["reason"] = safe(log["reason"]) if log["reason"]
        attempt["summary"] = safe(log["output"]["summary"]) if log["output"]
      end
    rescue Adapters::Blocked => error
      attempt.merge!("status" => "blocked", "reason" => error.message)
    rescue KeyError, TypeError, ArgumentError, NoMethodError
      attempt.merge!("status" => "blocked", "reason" => "Invalid worker result")
    end
    close_browser(state) if attempt["role"] == "acceptance"
    state["status"] = "ready"
    save("#{folder}/state.json", state)
    puts JSON.pretty_generate(attempt)
    attempt["status"] == "done" ? 0 : 1
  end

  def recover(folder, state, args)
    case state["status"]
    when "opening browser"
      ensure_that(args.empty?, "Invalid recovery arguments")
      close_browser(state)
      state["attempts"].last.merge!("status" => "blocked", "reason" => "Browser setup interrupted")
      state["status"] = "ready"
      return 1
    when "preflight", "creating worktree", "creating session"
      ensure_that(args.empty?, "Invalid recovery arguments")
      return setup(folder, state)
    when "publishing"
      ensure_that(args.empty?, "Invalid recovery arguments")
      return reconcile(state)
    when "checking"
      ensure_that(args == ["--interrupted-check"], "Confirm the interrupted check has stopped")
      state["status"] = "ready"
      return 1
    end
    ensure_that(state["status"] == "dispatching", "No pending dispatch")
    attempt = state["attempts"].last
    temp = "#{folder}/#{attempt['number']}"
    log = attempt.slice("role", "number", "sha", "resume")
    if args == ["--unstarted"]
      File.write("#{temp}/started", "cancelled", mode: "wx")
      save("#{temp}/result.json", log.merge("status" => "failed", "reason" => "Worker never started",
                                           "pre_dispatch" => true))
    elsif args.first == "--interrupted" && args.size == 2
      ensure_that(File.file?("#{temp}/started") && !File.exist?("#{temp}/result.json"),
                  "Expected an interrupted worker without a result")
      ensure_that(head(state) == attempt["sha"], "Reconcile changed HEAD before recovery")
      conversation(log, args.last)
      save("#{temp}/result.json", log.merge("status" => "blocked", "reason" => "Interrupted worker"))
    else
      ensure_that(args.empty?, "Invalid recovery arguments")
    end
    finish(folder, state)
  end

  def run(args)
    File.umask(0077)
    action = args.shift
    return start(args) if action == "start"
    id = args.shift
    folder = action == "worker" ? id : File.join(ROOT, id)
    ensure_that(/\A[0-9a-f]{32}\z/.match?(File.basename(folder)) &&
                (action == "worker" || id == File.basename(folder)), "Invalid run ID")
    private_directory(folder)
    path = "#{folder}/state.json"
    state = JSON.parse(File.read(path))
    ensure_that(File.realpath(folder) == File.join(state_root(state["repo"]), state["id"]), "Invalid state location")
    authorize(state, "edit")
    return worker(folder, state, *args) if action == "worker"
    File.open("#{folder}/lock", "a") do |lock|
      ensure_that(lock.flock(File::LOCK_EX | File::LOCK_NB), "Run already active")
      state = JSON.parse(File.read(path))
      authorize(state, "edit")
      if action == "status"
        readiness = integration(state)
        save(path, state)
        phase = state["status"] == "ready" ? "idle" : state["status"]
        puts JSON.pretty_generate(state.merge("status" => phase, "integration" => readiness))
        return 0
      end
      state.delete("blocked")
      if action == "recover"
        code = recover(folder, state, args)
      else
        ensure_that(state["status"] == "ready", "Reconcile unfinished setup or dispatch first")
        code = case action
               when "run" then launch(folder, state, args)
               when "check" then check(folder, state, *args)
               when "decide" then decide(state, *args)
               when "defer-acceptance" then defer_acceptance(state, *args)
               when "prepare" then prepare(folder, state, *args)
               when "ci" then ci(state)
               else raise Blocked, "Unknown operation"
               end
      end
      save(path, state)
      code
    rescue Blocked => error
      state["blocked"] = error.message
      save(path, state)
      raise
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    exit Workflow.new.run(ARGV)
  rescue Adapters::Blocked => error
    abort "Blocked: #{error.message}"
  rescue StandardError
    abort "Blocked: invalid arguments, state, prerequisite or CLI response"
  end
end
