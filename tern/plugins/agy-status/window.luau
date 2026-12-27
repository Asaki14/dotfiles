--!strict

local script = tern.plugin.dir .. "/scripts/agy_status.py"
local base_css = tern.fs.read(tern.plugin.dir .. "/agy-status.css")
tern.css("agy-status", base_css)

-- Matches OMP composer's gauge icon for .sf-rate (TPS), tinted to the omacosy muted-light tone.
local function gauge_data_url(hex: string): string
	local encoded = string.gsub(hex, "#", "%%23")
	return "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='1.75 1 20.5 20.5' fill='none' stroke='"
		.. encoded
		.. "' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M4.2 18a9 9 0 1 1 15.6 0M12 13l4-4'/%3E%3C/svg%3E"
end

-- Matches OMP/Tern's native `cache` -> `database` icon, tinted to the omacosy muted-light tone.
local function cache_data_url(hex: string): string
	local encoded = string.gsub(hex, "#", "%%23")
	return "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' fill='none' stroke='"
		.. encoded
		.. "' stroke-width='1.45' stroke-linecap='round' stroke-linejoin='round'%3E%3Cellipse cx='8' cy='3.333' rx='6' ry='2'/%3E%3Cpath d='M2 3.333v9.333a6 2 0 0 0 12 0V3.333'/%3E%3Cpath d='M2 8a6 2 0 0 0 12 0'/%3E%3C/svg%3E"
end

local function read_rate_color(): string
	local home = tern.getenv("HOME")
	if home == nil then
		return "#abb5e0"
	end
	local theme_path = home .. "/.omp/agent/themes/omacosy.tern.css"
	if not tern.fs.exists(theme_path) then
		return "#abb5e0"
	end
	local ok, content = pcall(tern.fs.read, theme_path)
	if not ok or type(content) ~= "string" then
		return "#abb5e0"
	end
	local color = string.match(content, "%-%-sf%-p%-muted:%s*(#[0-9a-fA-F]+)")
	if color == nil then
		color = string.match(content, "%-%-sf%-p%-text:%s*(#[0-9a-fA-F]+)")
	end
	return color or "#abb5e0"
end

type Transcript = {
	available: boolean?,
	hit_pct: number?,
	tps: number?,
}

type Prediction = {
	text: string?,
	path: string?,
	turn_start_step: number?,
}

type Handoff = {
	conversation_id: string?,
	title: string?,
	cwd: string?,
	resume_command: string?,
	created_at: number?,
}

type StatusPayload = {
	active: boolean?,
	transcript: Transcript?,
	prediction: Prediction?,
	handoff: Handoff?,
}

local fetching = false
local repoll_needed = false
local last_dynamic_css = ""
local current_prediction: Prediction? = nil
local current_handoff: Handoff? = nil
local last_notified_handoff_id = ""
local last_payload: StatusPayload? = nil
local last_agy_cwd = ""
local last_agy_title = ""
local right_bound_by_us = false
local editor_id_by_pane: { [number]: string } = {}
local ACCEPT_ACTION = "plugin.agy-status.accept_prediction"

local function css_escape(text: string): string
	local escaped = string.gsub(text, "\\", "\\\\")
	escaped = string.gsub(escaped, '"', '\\"')
	escaped = string.gsub(escaped, "\n", " ")
	return escaped
end

local function render_inline_css(payload: StatusPayload)
	if not payload.active then
		if last_dynamic_css ~= "" then
			tern.css("agy-status-inline", "")
			last_dynamic_css = ""
		end
		return
	end

	local tr = payload.transcript
	local parts: { string } = {}
	local bar = '.sf-dock:not(.sf-folded) [data-role="omp.composer.bar"]:not(:has(> [data-role="omp.composer.usage"]))'
	local acp_dock = '.sf-dock:not(.sf-folded):has([data-role="omp.composer.bar"]):not(:has([data-role="omp.composer.usage"]))'

	-- cache_hit (order 20): OMP database icon + percentage.
	if tr ~= nil and tr.available and tr.hit_pct ~= nil then
		local icon = cache_data_url(read_rate_color())
		local hit = string.format("%.0f%%", tr.hit_pct)
		table.insert(
			parts,
			bar
				.. ' > [data-role="omp.composer.extras"]::before { content: "'
				.. css_escape(hit)
				.. '"; padding-left: 16px; color: var(--t3); background-image: url("'
				.. icon
				.. '"); background-size: 12px 12px; background-position: left center; background-repeat: no-repeat; }'
		)
	end

	-- TPS (order 30): gauge icon + "XX.X tok/s" in --t2, matching Tern/OMP's .sf-rate.
	if tr ~= nil and tr.available and tr.tps ~= nil then
		local icon = gauge_data_url(read_rate_color())
		local tps_text = string.format("%.1f tok/s", tr.tps)
		table.insert(
			parts,
			bar
				.. '::before { order: 30; content: "'
				.. css_escape(tps_text)
				.. '"; padding-left: 16px; margin-left: 4px; color: var(--t2); background-image: url("'
				.. icon
				.. '"); background-size: 12px 12px; background-position: left center; background-repeat: no-repeat; }'
		)
	end

	-- Next-prompt ghost suggestion inside the empty ACP composer input box.
	-- Render via .sf-ed-text::after so it inherits the exact font family, size,
	-- weight, and line-height of text typed in the composer.
	local pred = payload.prediction
	if pred ~= nil and pred.text ~= nil and pred.text ~= "" then
		table.insert(
			parts,
			acp_dock .. " .sf-editor.empty .sf-ed-ph { display: none !important; }"
		)
		table.insert(
			parts,
			acp_dock
				.. ' .sf-editor.empty .sf-ed-text:has(> .sf-ed-ph)::after { content: "'
				.. css_escape(pred.text .. "   →")
				.. '"; color: var(--t4, rgba(178, 183, 204, 0.55)); white-space: pre-wrap; pointer-events: none; }'
		)
	end

	local next_css = table.concat(parts, "\n")
	if next_css ~= last_dynamic_css then
		tern.css("agy-status-inline", next_css)
		last_dynamic_css = next_css
	end
end

local function focused_agy_pane(cx: WindowCx?): number?
	if cx == nil then
		return nil
	end
	local pane = cx.session:focused()
	if pane == nil then
		return nil
	end
	local info = cx.session:pane(pane)
	if info == nil then
		return nil
	end
	if info.kind == "agent" and info.program == "agy" then
		return pane
	end
	return nil
end

local function find_editor_node(node: any): any
	if type(node) ~= "table" then
		return nil
	end
	if node.k == "editor" then
		return node
	end
	local children = node.c
	if type(children) == "table" then
		for _, child in children do
			local found = find_editor_node(child)
			if found ~= nil then
				return found
			end
		end
	end
	return nil
end

local function composer_is_empty(cx: WindowCx?, pane: number?): boolean
	if cx == nil or pane == nil then
		return false
	end

	local function check_editor(editor: any): boolean?
		if type(editor) ~= "table" or editor.k ~= "editor" then
			return nil
		end
		if type(editor.id) == "string" and editor.id ~= "" then
			editor_id_by_pane[pane] = editor.id
		end
		local props = editor.p
		if type(props) ~= "table" then
			return true
		end
		local text = props.text
		return text == nil or text == ""
	end

	local cached_id = editor_id_by_pane[pane]
	if cached_id ~= nil then
		local ok, surf = pcall(function()
			return cx.session:surface(pane, { root = cached_id, nodes = 8, depth = 4 })
		end)
		if ok and type(surf) == "table" then
			local editor = find_editor_node(surf.dock) or find_editor_node(surf.main)
			local empty = check_editor(editor)
			if empty ~= nil then
				return empty
			end
		end
		editor_id_by_pane[pane] = nil
	end

	local ok, surf = pcall(function()
		return cx.session:surface(pane, { nodes = 5000, depth = 32 })
	end)
	if not ok or type(surf) ~= "table" then
		return false
	end
	local dock = surf.dock
	if type(dock) ~= "table" then
		return false
	end
	local editor = find_editor_node(dock)
	local empty = check_editor(editor)
	if empty ~= nil then
		return empty
	end
	return false
end

local function keybind_value(cx: WindowCx?, lower_key: string, cap_key: string): any
	if cx == nil then
		return nil
	end
	local ok, binds = pcall(function()
		return cx.settings:keybinds()
	end)
	if not ok or type(binds) ~= "table" then
		return nil
	end
	return binds[lower_key] or binds[cap_key]
end

local function is_our_bind(val: any): boolean
	return val == ACCEPT_ACTION
end

local function cleanup_legacy_tab_bind(cx: WindowCx?)
	if cx == nil then
		return
	end
	if is_our_bind(keybind_value(cx, "tab", "Tab")) then
		pcall(function()
			cx.settings:reset("tab")
		end)
	end
end

local function release_right_bind(cx: WindowCx?)
	if cx == nil then
		return
	end
	cleanup_legacy_tab_bind(cx)
	local current = keybind_value(cx, "right", "Right")
	if right_bound_by_us or is_our_bind(current) then
		if current == nil or is_our_bind(current) then
			pcall(function()
				cx.settings:reset("right")
			end)
		end
		right_bound_by_us = false
	end
end

local function sync_right_bind(cx: WindowCx?)
	if cx == nil then
		return
	end
	cleanup_legacy_tab_bind(cx)
	local pane = focused_agy_pane(cx)
	local want_right = current_prediction ~= nil
		and current_prediction.text ~= nil
		and current_prediction.text ~= ""
		and pane ~= nil
		and composer_is_empty(cx, pane)

	if want_right then
		if not right_bound_by_us then
			local current = keybind_value(cx, "right", "Right")
			if current == nil or is_our_bind(current) then
				local ok = pcall(function()
					cx.settings:bind("right", ACCEPT_ACTION)
				end)
				if ok then
					right_bound_by_us = true
				end
			end
		end
	else
		release_right_bind(cx)
	end
end

local function forward_native_right(cx: WindowCx)
	local pane = cx.session:focused()
	if pane == nil then
		return
	end
	local info = cx.session:pane(pane)
	if info == nil then
		return
	end
	if info.kind == "terminal" then
		pcall(function()
			cx:run(pane, "\x1b[C")
		end)
	end
end

local function clear_prediction_state(cx: WindowCx?)
	local pred = current_prediction
	current_prediction = nil
	if pred ~= nil and pred.path ~= nil and pred.path ~= "" then
		tern.process.run({ "rm", "-f", pred.path }, { timeout_ms = 2000 }, function() end)
	end
	if last_payload ~= nil then
		last_payload.prediction = nil
		render_inline_css(last_payload)
	end
	release_right_bind(cx)
end

tern.command({
	id = "accept_prediction",
	title = "Accept Predicted Next Prompt",
	description = "Insert the predicted next prompt into the focused agy composer without sending",
	icon = "sparkle",
	keys = { "alt+l" },
	available = function(cx: WindowCx): boolean
		local pane = focused_agy_pane(cx)
		return current_prediction ~= nil
			and current_prediction.text ~= nil
			and current_prediction.text ~= ""
			and pane ~= nil
			and composer_is_empty(cx, pane)
	end,
	run = function(cx: WindowCx)
		release_right_bind(cx)
		local pane = focused_agy_pane(cx)
		local pred = current_prediction
		if pane == nil or pred == nil or pred.text == nil or pred.text == "" then
			forward_native_right(cx)
			return
		end
		if not composer_is_empty(cx, pane) then
			clear_prediction_state(cx)
			forward_native_right(cx)
			return
		end
		local text = pred.text
		clear_prediction_state(cx)
		cx:run(pane, text)
	end,
})

local function apply_payload(raw: string, cx: WindowCx?)
	if raw == "" then
		return
	end
	local ok, decoded = pcall(tern.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		tern.log.warn("agy-status: invalid json", raw)
		return
	end
	local payload = decoded :: StatusPayload
	last_payload = payload
	current_prediction = payload.prediction
	current_handoff = payload.handoff
	render_inline_css(payload)
	sync_right_bind(cx)

	local hf = payload.handoff
	if hf ~= nil and hf.conversation_id ~= nil and hf.conversation_id ~= "" then
		local now_sec = math.floor(tern.now() / 1000)
		local created = hf.created_at or 0
		if hf.conversation_id ~= last_notified_handoff_id and (now_sec - created) <= 90 then
			last_notified_handoff_id = hf.conversation_id
			if cx ~= nil then
				cx:toast("info", "⚡ Handoff 已就绪", "按 ⌃⇧H 在新标签页打开：" .. (hf.title or "Handoff"))
			end
		end
	end
end

local function capture_focused_agy(cx: WindowCx?)
	if cx == nil then
		return
	end
	local pane = cx.session:focused()
	if pane == nil then
		return
	end
	local info = cx.session:pane(pane)
	if info == nil then
		return
	end
	if info.kind == "agent" and info.program == "agy" then
		last_agy_cwd = info.cwd or ""
		last_agy_title = info.title or ""
	end
end

local function poll(cx: WindowCx?)
	capture_focused_agy(cx)
	sync_right_bind(cx)
	if fetching then
		repoll_needed = true
		return
	end
	fetching = true
	repoll_needed = false
	local cmd = { "python3", "-B", script }
	if last_agy_cwd ~= "" then
		table.insert(cmd, "--cwd")
		table.insert(cmd, last_agy_cwd)
	end
	if last_agy_title ~= "" then
		table.insert(cmd, "--title")
		table.insert(cmd, last_agy_title)
	end
	tern.process.run(cmd, { timeout_ms = 5000 }, function(res: ProcessResult, cb_cx: WindowCx?)
		fetching = false
		if res.status == 0 then
			apply_payload(res.stdout, cb_cx)
		else
			tern.log.warn("agy-status: script failed", res.stderr)
		end
		if repoll_needed then
			repoll_needed = false
			poll(cb_cx)
		end
	end)
end

local function burst_poll()
	for _, delay_ms in { 1500, 3500, 6000, 9000, 13000, 18000 } do
		tern.timer(delay_ms, function(cx: WindowCx?)
			poll(cx)
		end)
	end
end

tern.command({
	id = "send_prediction",
	title = "Send Predicted Next Prompt",
	description = "Submit the predicted next prompt directly to the focused agy chat",
	icon = "sparkle",
	available = function(cx: WindowCx): boolean
		return current_prediction ~= nil
			and current_prediction.text ~= nil
			and current_prediction.text ~= ""
			and focused_agy_pane(cx) ~= nil
	end,
	run = function(cx: WindowCx)
		local pane = focused_agy_pane(cx)
		local pred = current_prediction
		if pane == nil or pred == nil or pred.text == nil or pred.text == "" then
			return
		end
		local text = pred.text
		clear_prediction_state(cx)
		local ok, res = pcall(function()
			return cx.agents:try_ask(pane, text)
		end)
		if not ok or (type(res) == "table" and res.status ~= "accepted" and res.status ~= "queued") then
			cx:run(pane, text .. "\r")
		end
	end,
})

tern.command({
	id = "open_handoff",
	title = "Open Latest Handoff Session",
	description = "Open the latest agy handoff conversation in a new Tern ACP tab",
	icon = "branch",
	keys = { "ctrl+shift+h" },
	available = function(_cx: WindowCx): boolean
		return current_handoff ~= nil and current_handoff.conversation_id ~= nil and current_handoff.conversation_id ~= ""
	end,
	run = function(cx: WindowCx)
		local hf = current_handoff
		if hf == nil or hf.conversation_id == nil or hf.conversation_id == "" then
			cx:toast("info", "暂无待切入的 Handoff 会话")
			return
		end
		local args = { "tern", "new", "tab" }
		if hf.cwd ~= nil and hf.cwd ~= "" then
			table.insert(args, "--cwd")
			table.insert(args, hf.cwd)
		end
		table.insert(args, "--")
		table.insert(args, "agy")
		table.insert(args, "--resume")
		table.insert(args, hf.conversation_id)
		tern.process.run(args, { timeout_ms = 5000 }, function(res: ProcessResult, cb_cx: WindowCx?)
			if res.status ~= 0 and cb_cx ~= nil then
				cb_cx:copy(hf.resume_command or ("agy --resume " .. (hf.conversation_id or "")))
				cb_cx:toast("warning", "自动打开失败，已复制接续命令", hf.resume_command)
			end
		end)
	end,
})

local function schedule()
	tern.timer(5000, function(cx: WindowCx?)
		poll(cx)
		schedule()
	end)
end

tern.timer(0, function(cx: WindowCx?)
	poll(cx)
	schedule()
end)

tern.on("window_start", function(cx: WindowCx)
	sync_right_bind(cx)
	poll(cx)
end)

tern.on("unload", function(cx: WindowCx)
	release_right_bind(cx)
end)

tern.on("focus", function(_ev: any, cx: WindowCx)
	sync_right_bind(cx)
	poll(cx)
end)

tern.on("title", function(_ev: any, cx: WindowCx)
	poll(cx)
end)

tern.on("agent_state", function(_ev: any, cx: WindowCx)
	sync_right_bind(cx)
	poll(cx)
end)

tern.on("agent_finished", function(_ev: any, cx: WindowCx)
	sync_right_bind(cx)
	poll(cx)
	burst_poll()
end)
