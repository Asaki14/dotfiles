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

type Advisor = {
	enabled: boolean?,
	status: string?,
	label: string?,
}

type StatusPayload = {
	active: boolean?,
	transcript: Transcript?,
	advisor: Advisor?,
}

local fetching = false
local last_dynamic_css = ""

local function css_escape(text: string): string
	local escaped = string.gsub(text, "\\", "\\\\")
	escaped = string.gsub(escaped, '"', '\\"')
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

	-- Advisor status (order 20, right after cache_hit inside extras::after).
	local adv = payload.advisor
	if adv ~= nil and adv.enabled and adv.label ~= nil and adv.label ~= "" then
		local adv_color = "var(--t3)"
		if adv.status == "running" then
			adv_color = "var(--sf-p-warning, #f9e2af)"
		elseif adv.status == "lgtm" then
			adv_color = "var(--sf-p-success, #a6e3a1)"
		elseif adv.status == "findings" or adv.status == "error" then
			adv_color = "var(--sf-p-error, #f38ba8)"
		end
		table.insert(
			parts,
			bar
				.. ' > [data-role="omp.composer.extras"]::after { content: "'
				.. css_escape(adv.label)
				.. '"; margin-left: 10px; color: '
				.. adv_color
				.. "; }"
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

local function poll()
	if fetching then
		return
	end
	fetching = true
	tern.process.run({ "python3", "-B", script }, { timeout_ms = 5000 }, function(res: ProcessResult, _cx: WindowCx?)
		fetching = false
		if res.status == 0 then
			apply_payload(res.stdout)
		else
			tern.log.warn("agy-status: script failed", res.stderr)
		end
	end)
end

local function schedule()
	tern.timer(5000, function(_cx: WindowCx?)
		poll()
		schedule()
	end)
end

tern.timer(0, function(_cx: WindowCx?)
	poll()
	schedule()
end)

tern.on("focus", function(_ev: any, _cx: WindowCx)
	poll()
end)

tern.on("agent_state", function(_ev: any, _cx: WindowCx)
	poll()
end)

tern.on("agent_finished", function(_ev: any, _cx: WindowCx)
	poll()
end)
