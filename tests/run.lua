package.path = table.concat({
  "./lua/?.lua",
  "./lua/?/init.lua",
  package.path,
}, ";")

local function assert_eq(actual, expected, message)
  if actual ~= expected then
    error((message or "assertion failed") .. ": expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual))
  end
end

local function assert_truthy(value, message)
  if not value then
    error(message or "expected truthy value")
  end
end

local results = {}
local function test(name, fn)
  table.insert(results, { name = name, fn = fn })
end

local function reset_glaze()
  for _, module in ipairs({
    "glaze",
    "glaze.init",
    "glaze.runner",
    "glaze.checker",
    "glaze.view",
    "glaze.float",
    "glaze.text",
    "glaze.colors",
    "glaze.health",
  }) do
    package.loaded[module] = nil
  end

  for _, command in ipairs({ "Glaze", "GlazeUpdate", "GlazeInstall", "GlazeCheck" }) do
    pcall(vim.api.nvim_del_user_command, command)
  end

  return require("glaze")
end

test("setup is idempotent and preserves updated config", function()
  local glaze = reset_glaze()

  glaze.setup({ auto_check = { enabled = false }, concurrency = 2 })
  glaze.setup({ auto_check = { enabled = false }, concurrency = 7 })

  assert_eq(glaze.config.concurrency, 7, "second setup should update config")
  assert_truthy(vim.fn.exists(":Glaze") == 2, "Glaze command should exist")
  assert_truthy(vim.fn.exists(":GlazeUpdate") == 2, "GlazeUpdate command should exist")
  assert_truthy(vim.fn.exists(":GlazeInstall") == 2, "GlazeInstall command should exist")
  assert_truthy(vim.fn.exists(":GlazeCheck") == 2, "GlazeCheck command should exist")
end)

test("setup preserves explicit go command when goenv is installed", function()
  local glaze = reset_glaze()
  local original_executable = vim.fn.executable

  vim.fn.executable = function(name)
    if name == "goenv" then
      return 1
    end
    return original_executable(name)
  end

  glaze.setup({
    auto_check = { enabled = false },
    go_cmd = { "custom-go", "wrapper" },
  })
  vim.fn.executable = original_executable

  assert_eq(glaze.config.go_cmd[1], "custom-go", "explicit go command should not be replaced by goenv")
  assert_eq(glaze.config.go_cmd[2], "wrapper", "explicit go command arguments should be preserved")
end)

test("setup auto-detects goenv when go command is omitted", function()
  local glaze = reset_glaze()
  local original_executable = vim.fn.executable

  vim.fn.executable = function(name)
    if name == "goenv" then
      return 1
    end
    return original_executable(name)
  end

  glaze.setup({ auto_check = { enabled = false } })
  vim.fn.executable = original_executable

  assert_eq(glaze.config.go_cmd[1], "goenv", "omitted go command should use detected goenv")
  assert_eq(glaze.config.go_cmd[2], "exec", "goenv command should include exec")
  assert_eq(glaze.config.go_cmd[3], "go", "goenv command should run go")
end)

test("setup replaces goenv-detected go command wholesale on later explicit setup", function()
  local glaze = reset_glaze()
  local original_executable = vim.fn.executable

  vim.fn.executable = function(name)
    if name == "goenv" then
      return 1
    end
    return original_executable(name)
  end

  glaze.setup({ auto_check = { enabled = false } })
  glaze.setup({ go_cmd = { "go" } })
  vim.fn.executable = original_executable

  assert_eq(#glaze.config.go_cmd, 1, "explicit go command should not retain stale trailing elements")
  assert_eq(glaze.config.go_cmd[1], "go", "explicit go command should be used verbatim")
end)

test("register batches auto-install requests into one install call", function()
  local glaze = reset_glaze()
  local runner = require("glaze.runner")
  local original_install = runner.install
  local install_calls = {}

  runner.install = function(names, opts)
    table.insert(install_calls, {
      names = vim.deepcopy(names),
      opts = vim.deepcopy(opts),
    })
  end

  glaze.setup({
    auto_check = { enabled = false },
    auto_install = { enabled = true, silent = true },
  })

  glaze.is_installed = function()
    return false
  end

  glaze.register("freeze", "github.com/charmbracelet/freeze", { plugin = "freeze.nvim" })
  glaze.register("glow", "github.com/charmbracelet/glow", { plugin = "glow.nvim" })
  vim.wait(350)

  assert_eq(#install_calls, 1, "auto-install should batch into one runner call")
  table.sort(install_calls[1].names)
  assert_eq(install_calls[1].names[1], "freeze")
  assert_eq(install_calls[1].names[2], "glow")
  assert_eq(install_calls[1].opts.silent, true, "batched install should preserve silent option")

  runner.install = original_install
end)

test("register merges duplicate plugin registrations without duplicates", function()
  local glaze = reset_glaze()

  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false } })
  glaze.register("freeze", "github.com/charmbracelet/freeze", { plugin = "freeze.nvim" })
  glaze.register("freeze", "github.com/charmbracelet/freeze", { plugin = "freeze.nvim" })
  glaze.register("freeze", "github.com/charmbracelet/freeze", { plugin = "blast.nvim" })

  local binary = glaze.binaries().freeze
  assert_truthy(binary ~= nil, "binary should be registered")
  table.sort(binary.plugins)
  assert_eq(#binary.plugins, 2, "plugins list should stay deduplicated")
  assert_eq(binary.plugins[1], "blast.nvim")
  assert_eq(binary.plugins[2], "freeze.nvim")
end)

test("runner marks failed job starts as errors", function()
  local glaze = reset_glaze()
  local runner = require("glaze.runner")
  local original_jobstart = vim.fn.jobstart

  local callback_result = "unset"
  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false } })
  glaze.register("fake-glaze-binary", "example.com/fake/glaze", {
    plugin = "fake.nvim",
    callback = function(success)
      callback_result = success
    end,
  })
  glaze.is_installed = function()
    return false
  end
  vim.fn.jobstart = function()
    return -1
  end

  runner.install({ "fake-glaze-binary" }, { silent = true })
  vim.wait(100)
  vim.fn.jobstart = original_jobstart

  local tasks = runner.tasks()
  assert_eq(#tasks, 1, "failed job start should create one task")
  assert_eq(tasks[1].status, "error", "failed job start should mark task as error")
  assert_truthy(tasks[1].output[1]:match("Failed to start command"), "failed job start should keep output")
  assert_eq(runner.is_running(), false, "failed job start should drain the runner")
  assert_eq(callback_result, false, "failed job start should notify callbacks with false")
end)

test("runner deduplicates names within and across install requests", function()
  local glaze = reset_glaze()
  local runner = require("glaze.runner")
  local original_jobstart = vim.fn.jobstart
  local started = 0

  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false }, concurrency = 1 })
  glaze.register("fake-a", "example.com/fake/a")
  glaze.register("fake-b", "example.com/fake/b")
  glaze.is_installed = function()
    return false
  end
  vim.fn.jobstart = function()
    started = started + 1
    return started
  end

  runner.install({ "fake-a", "fake-a", "fake-b", "fake-b" }, { silent = true })
  runner.install({ "fake-a", "fake-b" }, { silent = true })
  vim.fn.jobstart = original_jobstart

  assert_eq(#runner.tasks(), 2, "each binary should be queued only once")
  assert_eq(started, 1, "concurrency limit should be respected")
  assert_eq(runner.stats().running, 1, "one binary should be running")
  assert_eq(runner.stats().pending, 1, "one distinct binary should be pending")
end)

test("runner releases slots after success and failure and drains the queue", function()
  local glaze = reset_glaze()
  local runner = require("glaze.runner")
  local checker = require("glaze.checker")
  local original_jobstart, original_refresh = vim.fn.jobstart, checker.refresh_version
  local jobs, refreshed, callbacks = {}, {}, {}
  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false }, concurrency = 1 })
  for _, name in ipairs({ "fake-a", "fake-b", "fake-c" }) do
    glaze.register(name, "example.com/" .. name, {
      callback = function(success)
        callbacks[name] = success
      end,
    })
  end
  glaze.is_installed = function()
    return false
  end
  vim.fn.jobstart = function(_, opts)
    table.insert(jobs, opts)
    return #jobs
  end
  checker.refresh_version = function(name)
    table.insert(refreshed, name)
  end
  local ok, err = pcall(function()
    runner.install({ "fake-a", "fake-b", "fake-c" }, { silent = true })
    assert_eq(#jobs, 1, "start only available slots")
    jobs[1].on_stdout(1, { "stdout", "" })
    jobs[1].on_stderr(1, { "stderr", "" })
    jobs[1].on_exit(1, 0)
    assert_eq(#jobs, 2, "success releases a slot")
    assert_eq(runner.is_running(), true)
    jobs[2].on_exit(2, 1)
    assert_eq(#jobs, 3, "failure releases a slot")
    jobs[3].on_exit(3, 0)
    vim.wait(100, function()
      return callbacks["fake-c"] ~= nil
    end)
    assert_eq(runner.is_running(), false, "final exit drains queue")
    local stats = runner.stats()
    assert_eq(stats.total, 3)
    assert_eq(stats.done, 2)
    assert_eq(stats.error, 1)
    assert_eq(stats.running, 0)
    assert_eq(stats.pending, 0)
    assert_eq(table.concat(refreshed, ","), "fake-a,fake-c", "refresh only successful installs")
    assert_eq(callbacks["fake-a"], true)
    assert_eq(callbacks["fake-b"], false)
    assert_eq(callbacks["fake-c"], true)
    local task = runner.tasks()[1]
    assert_eq(table.concat(task.output, ","), "stdout,stderr", "capture nonempty output from both streams")
    assert_eq(task.job_id, nil)
    assert_truthy(task.end_time >= task.start_time)
  end)
  vim.fn.jobstart, checker.refresh_version = original_jobstart, original_refresh
  if not ok then
    error(err)
  end
end)

test("runner abort cancels queued work before delayed exits", function()
  local glaze = reset_glaze()
  local runner = require("glaze.runner")
  local original_jobstart, original_jobstop = vim.fn.jobstart, vim.fn.jobstop
  local jobs, stopped = {}, {}
  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false }, concurrency = 1 })
  for _, name in ipairs({ "fake-a", "fake-b", "fake-c" }) do
    glaze.register(name, "example.com/" .. name)
  end
  glaze.is_installed = function()
    return false
  end
  vim.fn.jobstart = function(_, opts)
    table.insert(jobs, opts)
    return #jobs
  end
  vim.fn.jobstop = function(id)
    table.insert(stopped, id)
    return 1
  end
  local ok, err = pcall(function()
    runner.install({ "fake-a", "fake-b", "fake-c" }, { silent = true })
    runner.abort()
    assert_eq(table.concat(stopped, ","), "1", "stop only active jobs")
    assert_eq(runner.is_running(), false)
    assert_eq(runner.stats().error, 3, "cancel queued tasks too")
    for _, task in ipairs(runner.tasks()) do
      assert_eq(task.output[1], "Aborted by user")
    end
    jobs[1].on_exit(1, 143)
    assert_eq(#jobs, 1, "late exit must not launch cancelled tasks")
    assert_eq(runner.stats().pending, 0)
    assert_eq(runner.stats().running, 0)
  end)
  vim.fn.jobstart, vim.fn.jobstop = original_jobstart, original_jobstop
  if not ok then
    error(err)
  end
end)

test("runner prunes finished tasks on a new operation", function()
  local glaze = reset_glaze()
  local runner = require("glaze.runner")
  local original_jobstart = vim.fn.jobstart

  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false } })
  glaze.register("fake-a", "example.com/fake/a")
  glaze.register("fake-b", "example.com/fake/b")
  glaze.is_installed = function()
    return false
  end
  vim.fn.jobstart = function()
    return -1
  end

  runner.install({ "fake-a" }, { silent = true })
  vim.wait(100)
  assert_eq(#runner.tasks(), 1, "first operation should leave one task")

  runner.install({ "fake-b" }, { silent = true })
  vim.wait(100)
  vim.fn.jobstart = original_jobstart

  assert_eq(#runner.tasks(), 1, "finished tasks from prior operation should be pruned")
  assert_eq(runner.tasks()[1].binary.name, "fake-b", "only the current task should remain")
end)

test("checker compares versions and prereleases correctly", function()
  local glaze = reset_glaze()
  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false } })
  local is_newer = require("glaze.checker")._is_newer

  assert_eq(is_newer("v1.0.0", "v1.1.0"), true, "minor bump is newer")
  assert_eq(is_newer("v1.10.0", "v1.9.0"), false, "no false-positive on numeric ordering")
  assert_eq(is_newer("1.0.0", "v1.0.0"), false, "v-prefix normalized, equal")
  assert_eq(is_newer("v1.0.0-rc1", "v1.0.0"), true, "release is newer than prerelease")
  assert_eq(is_newer("v1.0.0", "v1.0.0-rc1"), false, "prerelease is not newer than release")
  assert_eq(is_newer("v1.0.0-rc1", "v1.0.0-rc2"), true, "rc1 -> rc2")
  assert_eq(is_newer("v1.0.0-rc2", "v1.0.0-rc10"), true, "rc2 -> rc10 (multi-digit)")
  assert_eq(is_newer("v1.0.0-rc10", "v1.0.0-rc2"), false, "rc10 is not older than rc2")
  assert_eq(
    is_newer("v0.0.0-20240101000000-aaaaaaaaaaaa", "v0.0.0-20240202000000-bbbbbbbbbbbb"),
    true,
    "pseudo-version date progression"
  )
end)

test("checker completes when latest version job fails to start", function()
  local glaze = reset_glaze()
  local checker = require("glaze.checker")
  local original_jobstart = vim.fn.jobstart
  local original_readfile = vim.fn.readfile
  local original_writefile = vim.fn.writefile

  local write_calls = 0
  vim.fn.jobstart = function()
    return -1
  end
  vim.fn.readfile = function()
    return {}
  end
  vim.fn.writefile = function()
    write_calls = write_calls + 1
    return 0
  end

  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false }, go_cmd = { "go" } })
  glaze.register("fake-glaze-binary", "example.com/fake/glaze")
  checker.check({ silent = true })
  vim.wait(50)

  vim.fn.jobstart = original_jobstart
  vim.fn.readfile = original_readfile
  vim.fn.writefile = original_writefile

  assert_eq(checker._checking, false, "failed job start should not leave checker running")
  assert_eq(write_calls, 1, "finished check should persist state once")

  local info = checker.get_update_info()["fake-glaze-binary"]
  assert_truthy(info ~= nil, "failed check should still record update info")
  assert_eq(info.has_update, false, "failed check should not report an update")
end)

test("checker ignores cached update info for unregistered binaries", function()
  local glaze = reset_glaze()
  local checker = require("glaze.checker")
  local original_readfile = vim.fn.readfile
  local original_writefile = vim.fn.writefile

  local cached_state = vim.json.encode({
    last_check = os.time(),
    update_info = {
      active = {
        installed_version = "v1.0.0",
        latest_version = "v1.1.0",
        has_update = true,
      },
      stale = {
        installed_version = "v1.0.0",
        latest_version = "v9.9.9",
        has_update = true,
      },
    },
  })

  vim.fn.readfile = function()
    return { cached_state }
  end
  vim.fn.writefile = function()
    error("auto_check should not write when frequency has not elapsed")
  end

  glaze.setup({ auto_check = { enabled = false }, auto_install = { enabled = false } })
  glaze.register("active", "example.com/active")
  checker.auto_check()

  vim.fn.readfile = original_readfile
  vim.fn.writefile = original_writefile

  local info = checker.get_update_info()
  assert_truthy(info.active ~= nil, "registered cached update info should load")
  assert_eq(info.active.has_update, true, "registered update flag should be preserved")
  assert_eq(info.stale, nil, "unregistered cached update info should be ignored")
end)

for _, case in ipairs(results) do
  local ok, err = pcall(case.fn)
  if not ok then
    io.stderr:write("FAIL: " .. case.name .. "\n" .. tostring(err) .. "\n")
    os.exit(1)
  end
  print("PASS: " .. case.name)
end
