--!strict

local script = tern.plugin.dir .. "/scripts/agy_status.py"
local css = tern.fs.read(tern.plugin.dir .. "/agy-status.css")
tern.css("agy-status", css)

type Transcript = {
	available: boolean?,
	conv_id: string?,
	model: string?,
	turns: number?,
	hit_pct: number?,
	last_ctx_fmt: string?,
	total_in_fmt: string?,
	total_cache_fmt: string?,
	total_out_fmt: string?,
	total_fmt: string?,
}

type UsageItem = {
	group: string?,
	label: string?,
	pct: number?,
	reset_at: string?,
	reset_in: string?,
}

type Usage = {
	available: boolean?,
	group: string?,
	label: string?,
	pct: number?,
	reset_at: string?,
	reset_in: string?,
	stale: boolean?,
	error: string?,
	items: { UsageItem }?,
}

type StatusPayload = {
	active: boolean?,
	transcript: Transcript?,
	usage: Usage?,
}

local state: StatusPayload? = nil
local fetching_local = false
local fetching_usage = false

local function apply_payload(raw: string)
	if raw == "" then
		return
	end
	local ok, decoded = pcall(tern.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		tern.log.warn("agy-status: invalid json", raw)
		return
	end
	state = decoded :: StatusPayload
	tern.chrome.refresh()
end

local function poll(refresh_usage: boolean)
	if refresh_usage then
		if fetching_usage then
			return
		end
		fetching_usage = true
	else
		if fetching_local then
			return
		end
		fetching_local = true
	end

	local args = { "python3", "-B", script }
	if refresh_usage then
		table.insert(args, "--refresh-usage")
	end

	tern.process.run(args, { timeout_ms = 12000 }, function(res: ProcessResult, _cx: WindowCx?)
		if refresh_usage then
			fetching_usage = false
		else
			fetching_local = false
		end
		if res.status == 0 then
			apply_payload(res.stdout)
		else
			tern.log.warn("agy-status: script failed", res.stderr)
		end
	end)
end

local function pct_label(value: number?): string
	if value == nil then
		return "—"
	end
	if math.floor(value) == value then
		return string.format("%d%%", value)
	end
	return string.format("%.0f%%", value)
end

local function quota_tone(pct: number?): string?
	if pct == nil then
		return nil
	end
	if pct <= 10 then
		return "error"
	end
	if pct <= 25 then
		return "warn"
	end
	return nil
end

tern.chrome.widget("cache-hit", {
	name = "AGY Cache Hit",
	description = "Prompt cache hit rate and token totals from the latest Antigravity transcript.",
	icon = "gauge",
	styles = { "text", "ring" },
	render = function(_pane: StatusPaneInfo?): WidgetView?
		if state == nil or not state.active then
			return nil
		end
		local tr = state.transcript
		if tr == nil or not tr.available then
			return nil
		end
		local hit = tr.hit_pct or 0
		local card = {
			{ label = "Model", text = tr.model or "unknown" },
			{ label = "Cache hit", text = string.format("%.1f%%", hit), meter = hit / 100 },
			{ label = "Last ctx", text = tr.last_ctx_fmt or "0" },
			{ label = "Input", text = tr.total_in_fmt or "0" },
			{ label = "Cache read", text = tr.total_cache_fmt or "0" },
			{ label = "Output", text = tr.total_out_fmt or "0" },
			{ label = "Turns", text = tostring(tr.turns or 0) },
		}
		return {
			text = pct_label(hit),
			value = hit / 100,
			title = string.format("Cache hit %.1f%% · %s in · %s cache · %s out", hit, tr.total_in_fmt or "0", tr.total_cache_fmt or "0", tr.total_out_fmt or "0"),
			card = card,
		}
	end,
})

tern.chrome.widget("tokens", {
	name = "AGY Context",
	description = "Latest Antigravity context size and session total tokens.",
	icon = "activity",
	styles = { "text" },
	render = function(_pane: StatusPaneInfo?): WidgetView?
		if state == nil or not state.active then
			return nil
		end
		local tr = state.transcript
		if tr == nil or not tr.available then
			return nil
		end
		return {
			text = string.format("%s ctx · %s out", tr.last_ctx_fmt or "0", tr.total_out_fmt or "0"),
			title = string.format("%s · Total %s tokens (%d turns)", tr.model or "Antigravity", tr.total_fmt or "0", tr.turns or 0),
			card = {
				{ label = "Model", text = tr.model or "unknown" },
				{ label = "Last context", text = tr.last_ctx_fmt or "0" },
				{ label = "Output total", text = tr.total_out_fmt or "0" },
				{ label = "Session total", text = tr.total_fmt or "0" },
			},
		}
	end,
})

tern.chrome.widget("quota", {
	name = "AGY Quota",
	description = "Remaining Antigravity quota from `agy usage` (cached 5 min).",
	icon = "sparkle",
	styles = { "bar", "ring", "text" },
	render = function(_pane: StatusPaneInfo?): WidgetView?
		if state == nil or not state.active then
			return nil
		end
		local u = state.usage
		if u == nil or not u.available or u.pct == nil then
			return nil
		end
		local reset_text = u.reset_in or ""
		local label = pct_label(u.pct)
		if reset_text ~= "" then
			label = string.format("%s · %s", label, reset_text)
		end
		local card = {
			{ label = u.group or "Quota", text = u.label or "Remaining", meter = u.pct / 100 },
			{ label = "Remaining", text = pct_label(u.pct) },
		}
		if reset_text ~= "" then
			table.insert(card, { label = "Resets in", text = reset_text })
		end
		if u.reset_at ~= nil and u.reset_at ~= "" then
			table.insert(card, { label = "Resets at", text = u.reset_at })
		end
		if u.stale then
			table.insert(card, { label = "Status", text = u.error or "stale cache", tone = "warn" })
		end
		return {
			text = label,
			value = u.pct / 100,
			tone = quota_tone(u.pct),
			title = string.format("%s — %s remaining%s", u.group or "Quota", pct_label(u.pct), if reset_text ~= "" then (" · resets in " .. reset_text) else ""),
			card = card,
		}
	end,
})

local function schedule_local()
	tern.timer(5000, function(_cx: WindowCx?)
		poll(false)
		schedule_local()
	end)
end

local function schedule_usage()
	tern.timer(300000, function(_cx: WindowCx?)
		poll(true)
		schedule_usage()
	end)
end

tern.timer(0, function(_cx: WindowCx?)
	poll(false)
	schedule_local()
	schedule_usage()
end)

tern.on("focus", function(_ev: any, _cx: WindowCx)
	poll(false)
end)

tern.on("agent_state", function(_ev: any, _cx: WindowCx)
	poll(false)
end)

tern.on("agent_finished", function(_ev: any, _cx: WindowCx)
	poll(false)
end)
