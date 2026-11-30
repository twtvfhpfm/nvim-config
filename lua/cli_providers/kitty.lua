-- Kitty CLI provider for CodeCompanion
-- Runs agents in a Kitty window/tab via remote control (kitty @).
--
-- Requirements:
--   1. Neovim started inside Kitty (KITTY_WINDOW_ID set), or KITTY_LISTEN_ON configured
--   2. kitty.conf: allow_remote_control yes  (or socket-only / partial)
--
-- Optional overrides via vim.g.codecompanion_kitty_cli:
--   kitty_bin       path to kitty binary (default: auto-detect, e.g. ~/.local/kitty.app/bin/kitty)
--   launch_type     "tab" | "window" | "os-window"  (default: "window")
--                     tab = new tab in the same Kitty OS window as Neovim
--                     window = new kitty window (split) in the current tab (default)
--                     os-window = new top-level Kitty OS window (avoid unless needed)
--   ready_delay_ms  ms to wait after launch before sending queued input (default: 1500)
--   attach_delay_ms ms to wait before pouring queued input into a bound window (default: 300)
--   focus_on_launch focus the Kitty agent window after launch (default: true)
--   focus_on_send   focus Kitty window on each :send (default: false)
--   keep_focus      keep Neovim focused when launching (default: true)
--   rename_attached rename a bound window to match its CodeCompanion label (default: false)
--   close_attached_on_stop close a bound window when the CLI session closes
--                     (default: false = detach only, leave the window running)
--
-- Binding to an existing window (instead of `kitty @ launch`):
--   set `vim.g.codecompanion_kitty_pending_window = <window id>` right before
--   `require("codecompanion.interactions.cli").create(...)`; this provider then
--   adopts that window. `CodeCompanion.Kitty.list_windows()` enumerates the
--   windows available for binding, and `codecompanion_kitty_multi.attach_window()`
--   wraps both in a picker.

local Queue = require("codecompanion.utils.queue")
local log = require("codecompanion.utils.log")

local api = vim.api

local DEFAULT_OPTS = {
  launch_type = "window",
  ready_delay_ms = 1500,
  attach_delay_ms = 300,
  focus_on_launch = true,
  focus_on_send = true,
  keep_focus = true,
  rename_attached = false,
  close_attached_on_stop = false,
}

local cached_kitty_bin ---@type string|nil

local function opts()
  return vim.tbl_deep_extend("force", DEFAULT_OPTS, vim.g.codecompanion_kitty_cli or {})
end

---Resolve kitty binary (not always on PATH when nvim runs inside Kitty)
---@return string
local function resolve_kitty_bin()
  if cached_kitty_bin then
    return cached_kitty_bin
  end

  local o = opts()
  if o.kitty_bin and o.kitty_bin ~= "" then
    cached_kitty_bin = o.kitty_bin
    return cached_kitty_bin
  end

  local candidates = {
    vim.fn.exepath("kitty"),
    vim.fn.exepath("kitten"),
  }

  local install = vim.env.KITTY_INSTALLATION_DIR
  if install and install ~= "" then
    table.insert(candidates, install .. "/bin/kitty")
    table.insert(candidates, install .. "/bin/kitten")
  end

  local home = vim.env.HOME or vim.fn.expand("~")
  table.insert(candidates, home .. "/.local/kitty.app/bin/kitty")
  table.insert(candidates, home .. "/.local/kitty.app/bin/kitten")
  table.insert(candidates, "/usr/bin/kitty")
  table.insert(candidates, "/usr/local/bin/kitty")

  for _, path in ipairs(candidates) do
    if path ~= "" and vim.uv.fs_stat(path) then
      cached_kitty_bin = path
      return cached_kitty_bin
    end
  end

  cached_kitty_bin = "kitty"
  return cached_kitty_bin
end

---@param result vim.SystemObj
---@param cmd_display? string
---@return string
local function format_error(result, cmd_display)
  local lines = {}
  if result.code ~= nil then
    lines[#lines + 1] = string.format("exit code: %s", tostring(result.code))
  end

  local stderr = (result.stderr or ""):gsub("%s+$", "")
  local stdout = (result.stdout or ""):gsub("%s+$", "")
  if stderr ~= "" then
    lines[#lines + 1] = stderr
  end
  if stdout ~= "" and stdout ~= stderr then
    lines[#lines + 1] = stdout
  end

  if #lines == 0 then
    lines[#lines + 1] = "no output from kitty"
    if vim.fn.exepath("kitty") == "" and resolve_kitty_bin() == "kitty" then
      lines[#lines + 1] = "kitty not found in PATH"
      lines[#lines + 1] = "set: vim.g.codecompanion_kitty_cli = { kitty_bin = \"...\" }"
    end
  end

  if cmd_display then
    lines[#lines + 1] = ""
    lines[#lines + 1] = cmd_display
  end
  return table.concat(lines, "\n")
end

---Environment for kitty subprocesses (vim.system may not inherit everything)
---@return table<string, string>
local function kitty_env()
  local env = {}
  for _, entry in ipairs(vim.fn.environ()) do
    local key, value = entry:match("^([^=]+)=(.*)$")
    if key then
      env[key] = value
    end
  end
  for _, key in ipairs({
    "KITTY_WINDOW_ID",
    "KITTY_PID",
    "KITTY_LISTEN_ON",
    "KITTY_INSTANCE",
    "HOME",
    "USER",
    "PATH",
    "TERM",
    "XDG_RUNTIME_DIR",
  }) do
    if vim.env[key] and vim.env[key] ~= "" then
      env[key] = vim.env[key]
    end
  end
  return env
end

---@return boolean
local function in_kitty()
  return vim.env.KITTY_WINDOW_ID ~= nil and vim.env.KITTY_WINDOW_ID ~= ""
end

---@param result vim.SystemObj
---@return boolean
local function is_ok(result)
  if result.code == 0 then
    return true
  end
  -- Some kitty builds return nil/1 but still print just the window id on stdout.
  -- Anything else (e.g. an error message that happens to contain digits) is a failure.
  local out = (result.stdout or ""):gsub("%s+$", "")
  return (result.code == nil or result.code == 1) and out:match("^%d+$") ~= nil
end

---Extract a JSON payload from `kitty @` output
---`kitty @` runs on a PTY, so the payload can carry control sequences or noise;
---and on PTY stderr is merged into stdout, so error text may be mixed in.
---@param raw string|nil
---@return string|nil
local function extract_json(raw)
  if not raw or raw == "" then
    return nil
  end
  raw = raw:gsub("\27%[[%d;?]*%a", "")
  local start = raw:find("[%[{]")
  local stop = raw:match(".*()[%]}]")
  if not start or not stop or stop < start then
    return nil
  end
  return raw:sub(start, stop)
end

---@param raw string|nil
---@return table|nil data
---@return string|nil error
local function decode_json(raw)
  local json = extract_json(raw)
  if not json then
    return nil, "no JSON in `kitty @` output"
  end
  local ok, data = pcall(vim.json.decode, json)
  if not ok or type(data) ~= "table" then
    return nil, "could not parse `kitty @` output"
  end
  return data
end

---@class CodeCompanion.CLI.Provider.Kitty
---@field agent table
---@field bufnr number
---@field nvim_pid number
---@field marker string
---@field title string
---@field match_title string
---@field match_env string
---@field running boolean
---@field ready boolean
---@field window_id number|nil
---@field attach_window number|nil Window to adopt instead of launching one
---@field attached boolean
---@field queue CodeCompanion.Queue
---@field ready_timer uv.uv_timer_t|nil
---@field consumer_timer uv.uv_timer_t|nil
---@field watch_timer uv.uv_timer_t|nil
local Kitty = {}

---Kitty --match value: prefer window id (exact), fall back to unique title
---@return string
function Kitty:_match()
  if self.window_id then
    return "id:" .. tostring(self.window_id)
  end
  return self.match_title
end

---Append --match to a kitty @ subcommand
---@param subcmd string[]
---@param stdin? string
---@return vim.SystemObj
function Kitty:_target(subcmd, stdin)
  local args = vim.list_extend({ subcmd[1], "--match", self:_match() }, vim.list_slice(subcmd, 2))
  return self:_kitty(args, stdin)
end

---`--to` target for remote control when not attached to a TTY (e.g. vim.system)
---@return string[]
local function rc_prefix()
  local listen = vim.env.KITTY_LISTEN_ON
  if listen and listen ~= "" then
    return { "--to", listen }
  end
  return {}
end

---Run `kitty @ …` (PTY + full env; needed when vim.system has no TTY)
---@param args string[]
---@param stdin? string
---@param timeout_ms? number jobwait 上限（默认 10000；看门狗探测用更短的值）
---@return vim.SystemObj|table
local function kitty_cmd(args, stdin, timeout_ms)
  local bin = resolve_kitty_bin()
  local cmd = vim.list_extend({ bin, "@" }, rc_prefix())
  vim.list_extend(cmd, args)

  if stdin then
    return vim.system(cmd, { stdin = stdin, text = true, env = kitty_env() })
  end

  local out_lines = {}
  local err_lines = {}
  local jid = vim.fn.jobstart(cmd, {
    pty = true,
    env = kitty_env(),
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data)
      vim.list_extend(out_lines, data)
    end,
    on_stderr = function(_, data)
      vim.list_extend(err_lines, data)
    end,
  })

  if jid <= 0 then
    return { code = 1, stdout = "", stderr = "jobstart failed for kitty @" }
  end

  local rv = vim.fn.jobwait({ jid }, timeout_ms or 10000)
  local code = type(rv[1]) == "number" and rv[1] or 1
  return {
    code = code,
    stdout = table.concat(out_lines, "\n"),
    stderr = table.concat(err_lines, "\n"),
  }
end

---Window id the caller asked us to adopt (set right before CLI.create)
---@return number|nil
local function pending_attach_window()
  local wid = vim.g.codecompanion_kitty_pending_window
  if type(wid) == "number" then
    return wid
  end
  if type(wid) == "string" then
    return tonumber(wid)
  end
  return nil
end

---@return string[]
function Kitty:_rc_prefix()
  return rc_prefix()
end

---@param args string[]
---@param stdin? string
---@param timeout_ms? number
---@return vim.SystemObj|table
function Kitty:_kitty(args, stdin, timeout_ms)
  return kitty_cmd(args, stdin, timeout_ms)
end

---@param args string[]
---@return string
function Kitty:_cmd_display(args)
  local parts = vim.list_extend({ resolve_kitty_bin(), "@" }, self:_rc_prefix())
  vim.list_extend(parts, args)
  return table.concat(parts, " ")
end

---Launch agent inside the current Kitty instance (`kitty @ launch`, not `kitty --detach`)
---@return vim.SystemObj
function Kitty:_launch_rc()
  local o = opts()
  local launch_title = (self.display_name and self.display_name ~= "") and self.display_name or self.title
  local launch_args = {
    "launch",
    "--type",
    o.launch_type,
    "--title",
    launch_title,
    "--cwd",
    vim.fn.getcwd(),
    "--env",
    "CODECOMPANION_CLI_ID=" .. self.marker,
  }
  if o.keep_focus and not o.focus_on_launch then
    table.insert(launch_args, "--keep-focus")
  end
  local cmd = vim.list_extend(launch_args, { "--", self.agent.cmd })
  vim.list_extend(cmd, self.agent.args or {})
  return self:_kitty(cmd)
end

---Extract window id from `kitty @ ls` JSON (single object or os-window list)
---@param data table
---@return number|nil
local function parse_window_id(data)
  if data.id and type(data.id) == "number" then
    return data.id
  end
  if data.windows and data.windows[1] and data.windows[1].id then
    return data.windows[1].id
  end
  for _, os_win in ipairs(data) do
    for _, tab in ipairs(os_win.tabs or {}) do
      for _, win in ipairs(tab.windows or {}) do
        if win.id then
          return win.id
        end
      end
    end
  end
  return nil
end

---Find kitty window id for this instance (env marker is most reliable)
---@return number|nil
function Kitty:_find_window_id()
  local result = self:_kitty({ "ls", "--match", self.match_env })
  if result.code == 0 then
    local data = decode_json(result.stdout)
    if data then
      local wid = parse_window_id(data)
      if wid then
        return wid
      end
    end
  end

  -- Fallback: title (cursor-agent may override TTY title)
  result = self:_kitty({ "ls", "--match", self.match_title })
  if result.code == 0 then
    local data = decode_json(result.stdout)
    if data then
      return parse_window_id(data)
    end
  end

  return nil
end

---@param bufnr number
---@param lines string[]
function Kitty:_set_status(bufnr, lines)
  if not api.nvim_buf_is_valid(bufnr) then
    return
  end
  api.nvim_set_option_value("modifiable", true, { buf = bufnr })
  api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  api.nvim_set_option_value("modifiable", false, { buf = bufnr })
end

-- 返回三态，不能把「查不到」和「查失败」混成一个 false：
--   true  = 窗口确实在
--   false = 窗口确实不在了（kitty 明确回 "No matching windows"）
--   nil   = 探测本身失败（jobwait 超时 -3、socket 抖动、JSON 解析失败），**未知**
-- 早期实现把 nil 当 false，一次偶发失败就会让看门狗永久判死，
-- 但拆除路径又因为 running/window_id 已被清空而不会关窗口 —— 表现出来就是
-- 「kitty 窗口还在，<leader>as 却说没有运行中的 agent」。
local PROBE_TIMEOUT_MS = 3000
---@param wid number
---@return boolean|nil
function Kitty:_window_exists_id(wid)
  local result = self:_kitty({ "ls", "--match", "id:" .. tostring(wid) }, nil, PROBE_TIMEOUT_MS)
  if result.code ~= 0 then
    local err = string.format("%s%s", result.stderr or "", result.stdout or "")
    -- 只有这句才是"确实没有这个窗口"；其它一律当探测失败，交给调用方保持现状
    if err:find("No matching windows") then
      return false
    end
    log:warn(
      "kitty @ ls --match id:%s failed (code=%s): %s",
      tostring(wid),
      tostring(result.code),
      err:gsub("%s+", " "):sub(1, 200)
    )
    return nil
  end
  local data = decode_json(result.stdout)
  if not data then
    log:warn("kitty @ ls --match id:%s returned unparsable output", tostring(wid))
    return nil
  end
  for _, os_win in ipairs(data) do
    for _, tab in ipairs(os_win.tabs or {}) do
      for _, win in ipairs(tab.windows or {}) do
        if win.id == wid then
          return true
        end
      end
    end
  end
  return false
end

---窗口是否存在；nil = 本次探测失败（未知），不代表窗口没了
---@return boolean|nil
function Kitty:_window_exists()
  if not self.window_id then
    return false
  end
  return self:_window_exists_id(self.window_id)
end

---Best-effort working directory of an existing window
---@param wid number
---@return string|nil
function Kitty:_window_cwd(wid)
  local result = self:_kitty({ "ls", "--match", "id:" .. tostring(wid) })
  if result.code ~= 0 then
    return nil
  end
  local data = decode_json(result.stdout)
  if not data then
    return nil
  end
  for _, os_win in ipairs(data) do
    for _, tab in ipairs(os_win.tabs or {}) do
      for _, win in ipairs(tab.windows or {}) do
        if win.id == wid then
          local fp = (win.foreground_processes or {})[1]
          return (fp and fp.cwd) or win.cwd
        end
      end
    end
  end
  return nil
end

---A Kitty window that a CLI session can bind to
---@class CodeCompanion.CLI.Kitty.Window
---@field id number
---@field title string
---@field cmd string
---@field cwd string
---@field pid number|nil
---@field is_active boolean
---@field is_focused boolean

---Enumerate Kitty windows available for binding
---@param opts? { all_tabs?: boolean, exclude_self?: boolean }
---@return CodeCompanion.CLI.Kitty.Window[] windows
---@return string|nil error
function Kitty.list_windows(opts)
  opts = opts or {}
  if not in_kitty() then
    return {}, "Neovim is not running inside Kitty"
  end

  local self_win = tonumber(vim.env.KITTY_WINDOW_ID)
  -- `ls --match` matches *windows* (fields: id, title, pid, cwd, cmdline, num,
  -- env, var, state, neighbor, recent) and knows nothing about `window_id`,
  -- which belongs to `--match-tab`. Ask for everything and narrow down here so
  -- the same code works across kitty versions.
  local result = kitty_cmd({ "ls", "--match", "all" })
  if result.code ~= 0 then
    return {}, format_error(result, "kitty @ ls --match all")
  end

  local data, derr = decode_json(result.stdout)
  if not data then
    local raw = vim.trim((result.stdout or ""):gsub("%s+", " "))
    return {}, string.format("%s (raw: %s)", derr, raw:sub(1, 300))
  end

  local windows, seen = {}, {}
  for _, os_win in ipairs(data) do
    for _, tab in ipairs(os_win.tabs or {}) do
      local holds_self = false
      for _, win in ipairs(tab.windows or {}) do
        if win.id == self_win then
          holds_self = true
        end
      end

      if opts.all_tabs or holds_self then
        for _, win in ipairs(tab.windows or {}) do
          local skip_self = opts.exclude_self ~= false and win.id == self_win
          if win.id and not skip_self and not seen[win.id] then
            seen[win.id] = true
            local fp = (win.foreground_processes or {})[1]
            local cmdline = (fp and fp.cmdline) or win.cmdline or {}
            windows[#windows + 1] = {
              id = win.id,
              title = win.title or "",
              cmd = type(cmdline) == "table" and table.concat(cmdline, " ") or tostring(cmdline),
              cwd = (fp and fp.cwd) or win.cwd or "",
              pid = win.pid,
              is_active = win.is_active == true,
              is_focused = win.is_focused == true,
            }
          end
        end
      end
    end
  end

  table.sort(windows, function(a, b)
    return a.id < b.id
  end)
  return windows, nil
end

---@param args { bufnr: number, agent: table }
---@return CodeCompanion.CLI.Provider.Kitty
function Kitty.new(args)
  local nvim_pid = vim.fn.getpid()
  -- pid + bufnr: unique across multiple Neovim instances in one Kitty
  local title = string.format("codecompanion-cli-%d-%d", nvim_pid, args.bufnr)
  local marker = string.format("%d-%d", nvim_pid, args.bufnr)
  local self = setmetatable({
    agent = args.agent,
    bufnr = args.bufnr,
    nvim_pid = nvim_pid,
    marker = marker,
    title = title,
    match_title = "title:" .. title,
    match_env = "env:CODECOMPANION_CLI_ID=" .. marker,
    running = false,
    ready = false,
    window_id = nil,
    attach_window = pending_attach_window(),
    attached = false,
    queue = Queue.new(),
    ready_timer = nil,
    consumer_timer = nil,
    watch_timer = nil,
    launch_cwd = nil,
    display_name = nil,
    agent_index = nil,
    prompt_labeled = false,
  }, { __index = Kitty })
  return self
end

---@param cwd string
---@return string
local function shorten_cwd(cwd)
  local home = vim.env.HOME or ""
  if home ~= "" and cwd:sub(1, #home) == home then
    cwd = "~" .. cwd:sub(#home + 1)
  end
  if #cwd > 44 then
    cwd = "…" .. cwd:sub(-43)
  end
  return cwd
end

---@param name string
---@return nil
function Kitty:set_kitty_title(name)
  if not name or name == "" then
    return
  end
  -- A bound window belongs to the user; do not take over its title unless asked
  if self.attached and not opts().rename_attached then
    return
  end
  if not self.running or not self.window_id then
    self._pending_kitty_title = name
    return
  end
  self._pending_kitty_title = nil
  -- Permanent title: cursor-agent may override TTY title; re-apply after ready_delay_ms too
  self:_target({ "set-window-title", name })
end

---Refresh the placeholder buffer that represents this session in Neovim
---@return nil
function Kitty:_render_status()
  if self.attached then
    self:_set_status(self.bufnr, {
      "CodeCompanion · Kitty (bound)",
      "",
      string.format("Name: %s", self.display_name or "-"),
      string.format("Window id: %s", self.window_id and tostring(self.window_id) or "?"),
      string.format("Cwd: %s", shorten_cwd(self.launch_cwd or vim.fn.getcwd())),
      "",
      "Prompts are sent to this existing Kitty window.",
      "Use <leader>as to focus it.",
    })
    return
  end

  self:_set_status(self.bufnr, {
    "CodeCompanion · Kitty",
    "",
    string.format("Name: %s", self.display_name or "-"),
    string.format("Cwd: %s", shorten_cwd(self.launch_cwd or vim.fn.getcwd())),
    string.format("Kitty window id: %s", self.window_id and tostring(self.window_id) or "?"),
    "",
    "Prompts are sent from Neovim. Use <leader>as to focus this Kitty window.",
  })
end

---@param name string
---@return nil
function Kitty:set_display_name(name)
  self.display_name = name
  self:set_kitty_title(name)
  self:_render_status()
end

---@param text string
---@return nil
function Kitty:note_prompt(text)
  -- Naming is handled by codecompanion_kitty_multi.set_label
end

---Poll until the Kitty agent window is closed, then notify Neovim to tear down CLI state
---
--- 判死条件收紧为「连续 WATCH_MISS_MAX 次明确不存在」：
---   · true  → 清零计数
---   · nil   → 探测失败（超时/抖动），保持存活，不计入缺失次数
---   · false → 累加缺失次数，达到阈值才拆会话（并打日志，别再无迹可查）
---@private
local WATCH_MISS_MAX = 3

---@private
function Kitty:_start_watchdog()
  self:_close_timer("watch_timer")
  local misses = 0
  self.watch_timer = vim.uv.new_timer()
  self.watch_timer:start(
    1000,
    1000,
    vim.schedule_wrap(function()
      if not self.running then
        return self:_close_timer("watch_timer")
      end

      local exists = self:_window_exists()
      if true == exists then
        misses = 0
        return
      elseif nil == exists then
        -- 探测没有结论：不动状态，等下一轮
        return
      end

      misses = misses + 1
      self.watch_misses = misses
      log:warn(
        "Kitty window id:%s not found (%d/%d)",
        tostring(self.window_id),
        misses,
        WATCH_MISS_MAX
      )
      if misses < WATCH_MISS_MAX then
        return
      end

      log:info(
        "Kitty window id:%s is gone, detaching CodeCompanion CLI (buffer %d)",
        tostring(self.window_id),
        self.bufnr
      )
      -- 以前这里完全静默：用户只看到「<leader>as 说没有 agent」而 kitty 窗口还在。
      -- 现在至少说清楚是哪个窗口没了；若是误判，<leader>ab 可以重新绑上。
      vim.notify(
        string.format(
          "Kitty window id:%s closed, CodeCompanion CLI detached"
            .. " (rebind with <leader>ab if the window is still open)",
          tostring(self.window_id)
        ),
        vim.log.levels.WARN
      )
      self.running = false
      self.ready = false
      self.watch_misses = 0
      local gone_wid = self.window_id
      self.window_id = nil
      self:_close_timers()
      if _G.codecompanion_kitty_providers then
        _G.codecompanion_kitty_providers[self.bufnr] = nil
      end
      vim.api.nvim_exec_autocmds("User", {
        pattern = "CodeCompanionKittyAgentExited",
        data = { bufnr = self.bufnr, window_id = gone_wid },
      })
      self:_close_timer("watch_timer")
    end)
  )
end

---Adopt an existing Kitty window instead of launching a new one
---@return boolean
function Kitty:_attach()
  local o = opts()
  local wid = self.attach_window
  if not wid or not self:_window_exists_id(wid) then
    return false
  end

  self.window_id = wid
  self.attached = true
  self.running = true
  self.launch_cwd = self:_window_cwd(wid) or vim.fn.getcwd()

  self:_render_status()

  if o.focus_on_launch then
    self:_target({ "focus-window" })
  end

  self.ready_timer = vim.uv.new_timer()
  self.ready_timer:start(
    o.attach_delay_ms,
    0,
    vim.schedule_wrap(function()
      self.ready = true
      self.ready_timer = nil
      if not self.queue:is_empty() then
        self:_consume()
      end
    end)
  )

  self:_start_watchdog()

  _G.codecompanion_kitty_providers = _G.codecompanion_kitty_providers or {}
  _G.codecompanion_kitty_providers[self.bufnr] = self

  log:debug(
    "Kitty CLI bound: window id=%d (nvim_pid=%d bufnr=%d)",
    wid,
    self.nvim_pid,
    self.bufnr
  )
  return true
end

---@return boolean
function Kitty:start()
  local o = opts()
  local pending = vim.g.codecompanion_kitty_pending_label
  if pending and pending ~= "" then
    self.display_name = pending
    self.prompt_labeled = true
  end

  if not in_kitty() then
    self:_set_status(self.bufnr, {
      "CodeCompanion Kitty provider",
      "",
      "Error: Neovim is not running inside Kitty.",
      "Start nvim from a Kitty window, or set KITTY_LISTEN_ON.",
      "",
      "Also ensure kitty.conf contains:",
      "  allow_remote_control yes",
    })
    log:error("Kitty CLI provider: not running inside Kitty")
    return false
  end

  if self.attach_window then
    if self:_attach() then
      return true
    end
    vim.notify(
      string.format(
        "Kitty window id:%s is gone, launching a new window instead",
        tostring(self.attach_window)
      ),
      vim.log.levels.WARN
    )
    self.attach_window = nil
    self.attached = false
  end

  -- kitty @ launch: stays inside the same Kitty app (tab/window), unlike `kitty --detach`
  -- which opens a new OS-level Kitty window.
  local launch_result = self:_launch_rc()
  local launch_ok = is_ok(launch_result)
  local wid = launch_ok and tonumber((launch_result.stdout or ""):match("%d+")) or nil

  -- A failed launch must be reported as such. Scanning for an existing window
  -- here could adopt an unrelated one (the scan can only match windows that
  -- carry our marker, but it should not run at all after a hard failure).
  if not launch_ok then
    local err = format_error(launch_result, self:_cmd_display({
      "launch",
      "--type",
      o.launch_type,
      "--title",
      self.title,
      "--cwd",
      vim.fn.getcwd(),
      "--env",
      "CODECOMPANION_CLI_ID=" .. self.marker,
      "--",
      self.agent.cmd,
    }))
    local err_lines = vim.split(err, "\n", { plain = true })
    local status_lines = {
      "CodeCompanion Kitty provider",
      "",
      "Failed to launch agent in Kitty:",
    }
    vim.list_extend(status_lines, err_lines)
    vim.list_extend(status_lines, {
      "",
      "Check: allow_remote_control yes in kitty.conf",
      "Restart Kitty after changing config (KITTY_LISTEN_ON must be set).",
    })
    self:_set_status(self.bufnr, status_lines)
    log:error("Kitty launch failed: %s", err)
    return false
  end

  if not wid then
    for _ = 1, 30 do
      wid = self:_find_window_id()
      if wid then
        break
      end
      vim.uv.sleep(100)
    end
  end

  if not wid then
    self:_set_status(self.bufnr, {
      "CodeCompanion Kitty provider",
      "",
      "Agent started in Kitty but window id could not be resolved.",
      "Marker: CODECOMPANION_CLI_ID=" .. self.marker,
      "",
      "KITTY_LISTEN_ON=" .. (vim.env.KITTY_LISTEN_ON or "(not set)"),
    })
    log:error("Kitty: could not resolve window id for marker %s", self.marker)
    return false
  end

  self.window_id = wid
  self.running = true
  self.launch_cwd = vim.fn.getcwd()

  if self.display_name and self.display_name ~= "" then
    self:set_kitty_title(self.display_name)
  end
  self:_render_status()

  if o.focus_on_launch and wid then
    self:_target({ "focus-window" })
  end

  self.ready_timer = vim.uv.new_timer()
  self.ready_timer:start(
    o.ready_delay_ms,
    0,
    vim.schedule_wrap(function()
      self.ready = true
      self.ready_timer = nil
      local title = self.display_name or self._pending_kitty_title
      if title and title ~= "" then
        self:set_kitty_title(title)
      end
      if not self.queue:is_empty() then
        self:_consume()
      end
    end)
  )

  self:_start_watchdog()

  _G.codecompanion_kitty_providers = _G.codecompanion_kitty_providers or {}
  _G.codecompanion_kitty_providers[self.bufnr] = self

  log:debug(
    "Kitty CLI launched: %s (nvim_pid=%d bufnr=%d window_id=%s)",
    self.agent.cmd,
    self.nvim_pid,
    self.bufnr,
    wid or "nil"
  )
  return true
end

---@param text string
---@param send_opts? { submit: boolean }
---@return boolean
function Kitty:send(text, send_opts)
  if not self.running then
    log:warn("Kitty CLI agent is not running")
    return false
  end

  self.queue:push({ text = text, submit = send_opts and send_opts.submit })
  if self.ready then
    self:_consume()
  end
  return true
end

---@return boolean
function Kitty:is_running()
  if not self.running then
    return false
  end
  local exists = self:_window_exists()
  -- nil = 探测失败（未知）：保持存活，交给看门狗用「连续 N 次」判死。
  -- 早期这里把 nil 当 false 直接写 running=false，一次超时就把会话判死。
  if false == exists then
    self.running = false
    return false
  end
  return true
end

---Focus the Kitty agent window (called after send)
---@return nil
function Kitty:focus_agent()
  if self.running and self.window_id then
    self:_target({ "focus-window" })
  end
end

---@return nil
function Kitty:stop()
  if _G.codecompanion_kitty_providers then
    _G.codecompanion_kitty_providers[self.bufnr] = nil
  end
  self:_close_timers()

  -- A bound window is the user's own window: detach by default, do not kill it
  local close = not self.attached or opts().close_attached_on_stop
  if close and self.running and self.window_id then
    pcall(function()
      self:_target({ "close-window" })
    end)
  end

  self.running = false
  self.ready = false
  self.attached = false
  self.window_id = nil
end

---@private
function Kitty:_consume()
  if self.consumer_timer then
    return
  end

  local o = opts()
  self.consumer_timer = vim.uv.new_timer()
  self.consumer_timer:start(0, 100, vim.schedule_wrap(function()
    if self.queue:is_empty() or not self.running then
      self:_close_timer("consumer_timer")
      return
    end

    local item = self.queue:pop()
    if item.text and item.text ~= "" then
      local payload = item.text:gsub("\r\n", "\n")
      -- Wrap in bracketed paste when the target has DECSET 2004 on: a raw
      -- multi-line chunk is treated as a piped "complete line" by some TUIs
      -- (dsh-tui submits it outright), while a bracketed paste is inserted as
      -- draft text and never auto-submits. `auto` stays inert for hosts that
      -- did not enable the mode.
      self:_target({ "send-text", "--bracketed-paste=auto", "--stdin" }, payload)
    end
    if item.submit then
      self:_target({ "send-key", "enter" })
    end

    if self.queue:is_empty() and o.focus_on_send then
      self:focus_agent()
    end
  end))
end

---@private
---@param field string
function Kitty:_close_timer(field)
  local timer = self[field]
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
  self[field] = nil
end

---@private
function Kitty:_close_timers()
  self:_close_timer("ready_timer")
  self:_close_timer("consumer_timer")
  self:_close_timer("watch_timer")
end

return Kitty
