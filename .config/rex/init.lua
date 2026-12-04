-- Rex config. Deployed as a file symlink by `bittersweet dotfiles`, then
-- `rex config reload`.
--
-- Cmd+W asks before it closes a pane whose program still runs (an agent, an
-- editor, a build). Rex asks by itself only for a program that reports a
-- status (working, blocked, unread or just finished), so a build or an editor
-- still closes at once. Remove this when Rex asks for any running program.
-- Limits: the tab close button and the menu items use only the Rex prompt.

local login_shells = { bash = true, fish = true, sh = true, zsh = true }

-- True only when closing the pane ends nothing: the program has exited, or a
-- login shell (argv0 starts with "-") sits at its prompt. A `zsh -c` pipeline
-- is not a login shell. A failed lookup returns false, so Rex asks.
local function pane_is_idle(info)
  if not info then return false end
  if info.last_exit ~= nil then return true end
  local fg = info.foreground
  if not fg or not login_shells[fg.name] then return false end
  return (fg.argv0 or ""):sub(1, 1) == "-"
end

-- osascript has no activation policy of its own: without Accessory the alert
-- opens behind Rex. The alert cancels itself after 20 s, inside the exec
-- timeout below, and gives focus back to Rex.
local confirm_script = [[
ObjC.import("AppKit")
function run(argv) {
  const app = $.NSApplication.sharedApplication
  const alert = $.NSAlert.alloc.init
  alert.messageText = "Close this pane?"
  alert.informativeText = argv[0] + " is still running. Closing the pane ends it."
  alert.addButtonWithTitle("Cancel")
  alert.addButtonWithTitle("Close Pane")
  app.setActivationPolicy($.NSApplicationActivationPolicyAccessory)
  app.activateIgnoringOtherApps(true)
  app.performSelectorWithObjectAfterDelayInModes("abortModal", $(), 20, $([$.NSModalPanelRunLoopMode]))
  const reply = alert.runModal
  const rex = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.superlogical.rex").firstObject
  if (!rex.isNil()) rex.activateWithOptions(0)
  return reply == $.NSAlertSecondButtonReturn ? "close" : "cancel"
}
]]

-- Asks in the command palette when the server has rex.ui.pick (Rex for Mac
-- preview.32 with server preview.21). Cancel is the first row, so Return
-- keeps the pane. Escape and no answer in 20 s also keep the pane. When no
-- app can show the question (an older server or app, or a busy palette), the
-- osascript alert asks.
local function confirmed(program)
  if rex.ui and rex.ui.pick then
    local choice, why = rex.ui.pick{
      title = program .. " is still running. Close this pane?",
      placeholder = "Closing the pane ends " .. program,
      timeout = 20,
      items = {
        { id = "cancel", title = "Cancel", subtitle = "Keep the pane" },
        { id = "close", title = "Close Pane", subtitle = "End " .. program },
      },
    }
    if choice ~= nil then return choice == "close" end
    if why == "cancelled" or why == "timeout" then return false end
  end
  local r = rex.exec({ "/usr/bin/osascript", "-l", "JavaScript", "-e", confirm_script, program }, { timeout = 25 })
  return r ~= nil and r.ok and r.stdout:match("^close") ~= nil
end

rex.action{
  name = "confirm_close",
  title = "Close Pane, Ask if a Program Runs",
  run = function(ctx)
    -- No focused pane (for example the sidebar has focus): do nothing.
    if not ctx.block_id then return end
    local info = rex.block.call("com.superlogical.terminal", "process", { block_id = ctx.block_id })
    if not pane_is_idle(info) then
      local fg = info and info.foreground
      local program = fg and (fg.argv0 or fg.name):match("[^/]+$") or "A program"
      if not confirmed(program) then return end
    end
    -- Close by ID: the alert can move the app's focus to another pane, and a
    -- pane.close binding does not close the pane on recent builds.
    rex.call("block.close", { session_id = ctx.session_id, block_id = ctx.block_id })
  end,
}

rex.bind("cmd+w", "confirm_close")

-- Jump to the next pane whose agent needs you, in every session on this
-- server and on every other server the app connects to (rex.servers()). A
-- pane counts when any of its status records (the program's own or a
-- sub-agent's) is blocked, or when its own record is error or done. Blocked
-- panes come first, oldest first; then error and done panes, newest first.
-- The server keeps a done record after you read it (the app tracks "seen"
-- itself), so pressing the key again moves on to the next pane in the list.
-- A call to another server fails with 409 until the action attaches to the
-- session, so the scan attaches first. A server that fails is skipped.
local terminal = "com.superlogical.terminal"
local rank = { blocked = 1, error = 2, done = 3 }

local function pane_need(srv, session_id, block_id)
  local st = srv.block.call(terminal, "program_status", { session_id = session_id, block_id = block_id })
  if not st or not st.records then return nil end
  local best, at
  for _, r in ipairs(st.records) do
    local counts = r.state == "blocked" or (r.id == nil and rank[r.state] ~= nil)
    if counts and (best == nil or rank[r.state] < rank[best]) then
      best, at = r.state, r.updated_at
    end
  end
  return best, at
end

local function scan(list, srv, remote)
  local sessions = srv.call("session.list", {})
  for _, s in ipairs(sessions and sessions.sessions or {}) do
    if remote then srv.call("session.attach", { session_id = s.session_id }) end
    local blocks = srv.call("session.list_blocks", { session_id = s.session_id })
    for _, b in ipairs(blocks and blocks.blocks or {}) do
      if b.creator_name == terminal and b.placement == "placed" then
        local state, at = pane_need(srv, s.session_id, b.block_id)
        if state then
          list[#list + 1] = {
            srv = srv, session_id = s.session_id, window_id = b.window_id,
            block_id = b.block_id, state = state, at = at or "",
          }
        end
      end
    end
  end
end

local function waiting_panes()
  local list = {}
  scan(list, rex, false)
  for _, label in ipairs(rex.servers()) do
    local ok, srv = pcall(rex.server, label)
    if ok then pcall(scan, list, srv, true) end
  end
  table.sort(list, function(a, b)
    if rank[a.state] ~= rank[b.state] then return rank[a.state] < rank[b.state] end
    if a.state == "blocked" then return a.at < b.at end
    return a.at > b.at
  end)
  return list
end

-- The client ID that this app has on another server: the app client there
-- with the same label as this client here, else the only app client there.
local function remote_app(srv, client_id)
  local mine
  local here = rex.call("client.list", {})
  for _, c in ipairs(here and here.clients or {}) do
    if c.client_id == client_id then mine = c.info and c.info.label end
  end
  local there = srv.call("client.list", {})
  local apps = {}
  for _, c in ipairs(there and there.clients or {}) do
    if c.info and c.info.kind == "app" then
      if mine and c.info.label == mine then return c.client_id end
      apps[#apps + 1] = c.client_id
    end
  end
  return #apps == 1 and apps[1] or nil
end

rex.action{
  name = "next_agent",
  title = "Go to Next Agent That Needs You",
  keywords = "blocked done waiting activity",
  run = function(ctx)
    local list = waiting_panes()
    if #list == 0 then return { found = 0 } end
    local pick = list[1]
    for i, p in ipairs(list) do
      if p.block_id == ctx.block_id then
        pick = list[i % #list + 1]
        break
      end
    end
    pick.srv.call("session.focus_block", { session_id = pick.session_id, block_id = pick.block_id })
    local select = { session_id = pick.session_id, window_id = pick.window_id }
    if pick.srv ~= rex then
      -- The app resolves a queued session.select on this server only. Ask the
      -- app's own client on the other server instead.
      local app = remote_app(pick.srv, ctx.client_id)
      if not app then return { found = #list, error = "the app is not a client of that server" } end
      pick.srv.call("client.perform", { client_id = app, action = "session.select", args = select, timeout_ms = 5000 })
    elseif pick.session_id ~= ctx.session_id then
      rex.client.queue("session.select", select)
    end
    return { found = #list, state = pick.state, block_id = pick.block_id }
  end,
}

rex.bind("cmd+shift+j", "next_agent")

-- The remote Rex host, over Rex's own ssh:// host mode. Rex runs the system
-- ssh with the alias and forwards one Unix socket to the remote server's
-- socket. The SSH alias comes from the first line of the hand-made file
-- ~/Library/Application Support/rex-remote-host/ssh-host, and the label from
-- the first line of the optional `label` file beside it, else "remote" (the
-- alias and the host name stay out of this tracked file). Declared only where
-- ssh-host exists: this file also deploys to the remote Rex host itself,
-- which has no such file.
-- The CLI uses this host. The Mac app ignores rex.host hosts (Rex feedback
-- 1568288235757637672): it needs the same ssh:// address in Settings ->
-- Remote Hosts.
local remote_host_dir = os.getenv("HOME") .. "/Library/Application Support/rex-remote-host"
local function first_line(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local line = f:read("*l")
  f:close()
  return line and line:match("^%s*(.-)%s*$") or nil
end
local ssh_alias = first_line(remote_host_dir .. "/ssh-host")
-- One word of letters, digits, dot, hyphen and underscore that starts with a
-- letter or digit (no ssh option injection): anything else declares no host.
if ssh_alias and ssh_alias:match("^%w[%w._-]*$") then
  local remote_label = first_line(remote_host_dir .. "/label")
  if remote_label == nil or remote_label == "" then remote_label = "remote" end
  rex.host{
    label = remote_label,
    endpoint = "ssh://" .. ssh_alias,
    icon = "globe",
  }
end
