--!strict

local script = tern.plugin.dir .. "/scripts/agy_status.py"
local base_css = tern.fs.read(tern.plugin.dir .. "/agy-status.css")
tern.css("agy-status", base_css)

-- Matches OMP composer's neutral gauge icon tinted to the omacosy muted color (#abb5e0 fallback).
local function gauge_data_url(hex: string): string
	local encoded = string.gsub(hex, "#", "%%23")
	return "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='1.75 1 20.5 20.5' fill='none' stroke='"
		.. encoded
		.. "' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M4.2 18a9 9 0 1 1 15.6 0M12 13l4-4'/%3E%3C/svg%3E"
end

local function read_muted_color(): string
	local home = tern.getenv("HOME")
	if home == nil then
		return "#8e96b7"
	end
	local theme_path = home .. "/.omp/agent/themes/omacosy.tern.css"
	if not tern.fs.exists(theme_path) then
		return "#8e96b7"
	end
	local ok, content = pcall(tern.fs.read, theme_path)
	if not ok or type(content) ~= "string" then
		return "#8e96b7"
	end
	local color = string.match(content, "%-%-sf%-p%-text:%s*(#[0-9a-fA-F]+)")
	if color == nil then
		color = string.match(content, "%-%-sf%-p%-muted:%s*(#[0-9a-fA-F]+)")
	end
	return color or "#8e96b7"
end

type Transcript = {
	available: boolean?,
	hit_pct: number?,
	tps: number?,
	last_ctx_fmt: string?,
	total_out_fmt: string?,
}

type Usage = {
	available: boolean?,
	pct: number?,
	reset_in: string?,
	stale: boolean?,
}

type StatusPayload = {
	active: boolean?,
	transcript: Transcript?,
	usage: Usage?,
}

local fetching_local = false
local fetching_usage = false
local last_dynamic_css = ""

local function css_escape(text: string): string
	local escaped = string.gsub(text, "\\", "\\\\")
	escaped = string.gsub(escaped, '"', '\\"')
	return escaped
end

local function pct_label(value: number?): string
	if value == nil then
		return ""
	end
	return string.format("%.0f%%", value)
end

local function quota_color_expr(pct: number?): string
	if pct == nil then
		return "var(--t3)"
	end
	if pct <= 10 then
		return "var(--bad, #f7768e)"
	end
	if pct <= 25 then
		return "var(--warn, #e0af68)"
	end
	return "var(--t3)"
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
	local u = payload.usage
	local parts: { string } = {}
	local bar = '.sf-dock:not(.sf-folded) [data-role="omp.composer.bar"]:not(:has(> [data-role="omp.composer.usage"]))'

	-- cache_hit (order 20): plain text, no icon, matching OMP's status bar.
	if tr ~= nil and tr.available and tr.hit_pct ~= nil then
		local hit = pct_label(tr.hit_pct)
		table.insert(
			parts,
			bar
				.. ' > [data-role="omp.composer.extras"]::before { content: "'
				.. css_escape(hit)
				.. '"; color: var(--t3); }'
		)
	end

	-- TPS (order 30): gauge icon, matching OMP's .sf-rate slot.
	if tr ~= nil and tr.available and tr.tps ~= nil then
		local icon = gauge_data_url(read_muted_color())
		local tps_text = string.format("%.0f tok/s", tr.tps)
		table.insert(
			parts,
			bar
				.. '::before { order: 30; content: "'
				.. css_escape(tps_text)
				.. '"; padding-left: 16px; margin-left: 6px; color: var(--t3); background-image: url("'
				.. icon
				.. '"); background-size: 12px 12px; background-position: left center; background-repeat: no-repeat; }'
		)
	end

	if u ~= nil and u.available and u.pct ~= nil then
		local quota = pct_label(u.pct)
		if u.reset_in ~= nil and u.reset_in ~= "" then
			quota = quota .. " · " .. u.reset_in
		end
		local color = quota_color_expr(u.pct)
		table.insert(
			parts,
			bar
				.. '::after { order: 50; margin-left: auto; margin-right: 4px; content: "'
				.. css_escape(quota)
				.. '"; color: '
				.. color
				.. '; }'
		)
	else
		-- Keep the trailing action pinned right even when quota has not loaded yet.
		table.insert(
			parts,
			bar
				.. ' > :is(.sf-place, .sf-tags) ~ :not(.sf-tags, .sf-caption, [data-role="omp.composer.extras"], .sf-rate, [data-role="omp.composer.usage"]) { margin-left: auto; }'
		)
	end

	local next_css = table.concat(parts, "\n")
	if next_css ~= last_dynamic_css then
		tern.css("agy-status-inline", next_css)
		last_dynamic_css = next_css
	end
end

local function apply_payload(raw: string)
	if raw == "" then
		return
	end
	local ok, decoded = pcall(tern.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		tern.log.warn("agy-status: invalid json", raw)
		return
	end
	render_inline_css(decoded :: StatusPayload)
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
