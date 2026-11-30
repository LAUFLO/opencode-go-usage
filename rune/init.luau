--!strict
local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

local REFRESH_SECONDS = 30
local USAGE_RPC = "/api/rpc/opencode-go-usage/get"
local CONSOLE_USAGE_RPC = "/api/rpc/opencode-go-usage/consoleUsage"
local MODELS_RPC = "/api/rpc/opencode-go-usage/models"
local STATS_API = "/api/experimental/session/stats"
local LIMITS_API = "/api/experimental/usage/limits"
local SESSION_API = "/api/session"

local function pct(v: any?): number
    if type(v) ~= "number" then return 0 end
    return math.max(0, math.min(100, v))
end

local function tone(v: number): string
    if v >= 90 then return "status-danger" end
    if v >= 70 then return "status-warning" end
    return "status-success"
end

local function fmt(v: number): string
    return string.format("%d%%", math.floor(v + 0.5))
end

local function duration(ms: number?): string
    if type(ms) ~= "number" or ms <= 0 then return "即将重置" end
    local m = math.floor(ms / 60000)
    if m >= 1440 then return string.format("%d 天 %d 小时", math.floor(m / 1440), math.floor((m % 1440) / 60)) end
    if m >= 60 then return string.format("%d 小时 %d 分钟", math.floor(m / 60), m % 60) end
    return string.format("%d 分钟", math.max(1, m))
end

local function tokens(v: any?): number
    if type(v) ~= "table" then return 0 end
    local c = type(v.cache) == "table" and v.cache or {}
    local n = 0
    for _, p in ipairs({ v.input, v.output, v.reasoning, c.read, c.write }) do if type(p) == "number" then n += p end end
    return n
end

local function compact(v: number): string
    if v >= 1000000000 then return string.format("%.2fB", v / 1000000000) end
    if v >= 1000000 then return string.format("%.2fM", v / 1000000) end
    if v >= 1000 then return string.format("%.1fK", v / 1000) end
    return tostring(v)
end

local function money(v: number): string
    if v <= 0 then return "$0.00" end
    if v < 0.01 then return string.format("$%.4f", v) end
    if v < 1 then return string.format("$%.3f", v) end
    return string.format("$%.2f", v)
end

local function trend(history: any?, key: string): string
    if type(history) ~= "table" or #history < 2 then return "24h 采样中" end
    local a, b = history[1] and history[1][key], history[#history] and history[#history][key]
    if type(a) ~= "number" or type(b) ~= "number" then return "24h 采样中" end
    local d = b - a
    return string.format("24h %s%.0f%%", d >= 0 and "+" or "", d)
end

local function forecast(meter: any?, windowMs: number): string
    if type(meter) ~= "table" or pct(meter.percent) <= 0 or type(meter.resetsAt) ~= "number" then return "按当前速度 · 暂无消耗" end
    local ok, now = pcall(function() return os.time() * 1000 end)
    if not ok then return "按当前速度 · 暂无消耗" end
    local left = math.max(0, meter.resetsAt - now)
    local elapsed = math.max(1, windowMs - left)
    local rate = pct(meter.percent) / elapsed
    if rate <= 0 then return "按当前速度 · 暂无消耗" end
    local toFull = (100 - pct(meter.percent)) / rate
    if now + toFull >= meter.resetsAt then return "按当前速度 · 本周期不会用完" end
    return "按当前速度 · " .. duration(toFull) .. "后用完"
end

local function dayStart(offset: number): number
    local d = os.date("*t")
    local base = os.time({ year = d.year, month = d.month, day = d.day, hour = 0, min = 0, sec = 0 })
    return base + offset * 86400
end

local function statsPath(offset: number): string
    local ok, path = pcall(function()
        return STATS_API .. "?from=" .. tostring(dayStart(offset) * 1000) .. "&to=" .. tostring(os.time() * 1000) .. "&tools=summary"
    end)
    if ok and type(path) == "string" then return path end
    return STATS_API
end

local function dayPath(offset: number): string
    local ok, path = pcall(function()
        local from = dayStart(offset)
        return STATS_API .. "?from=" .. tostring(from * 1000) .. "&to=" .. tostring((from + 86399) * 1000) .. "&tools=summary"
    end)
    if ok and type(path) == "string" then return path end
    return STATS_API
end

-- Visual tokens mirroring the Electron source: card radius 12 / pad 12 / gap 8,
-- tile radius 10 / pad 12, title 13, hint 10, big number 24, tile value 20.
local function card(title: string, children: { ui.Node }): ui.Node
    return ui.col({ grow = 1, minW = 0, pad = 12, gap = 8, radius = 12, fill = "surface-2", border = "border-weak" }, {
        ui.text(title, { size = 13, weight = "semibold" }),
        table.unpack(children),
    })
end

local function tile(label: string, value: number, text: string, hint: string): ui.Node
    return ui.col({ grow = 1, minW = 0, pad = 12, gap = 4, radius = 10, fill = "surface-2", border = "border-weak" }, {
        ui.text(label, { size = 11, color = "text-weak" }),
        ui.metric({ value = value, text = text, size = 20, weight = "semibold" }),
        ui.text(hint, { size = 10, color = "text-weaker" }),
    })
end

local function progressBar(value: number): ui.Node
    return ui.col({ w = "full", h = 8, radius = 999, fill = "surface-3", clip = true }, {
        ui.row({ w = "full", h = 8 }, {
            ui.box({ grow = math.max(0.1, value), h = 8, fill = tone(value) }),
            ui.box({ grow = math.max(0.1, 100 - value), h = 8 }),
        }),
        ui.box({ pin = { left = "90%", top = -2, bottom = -2 }, w = 1, fill = "status-danger" }),
    })
end

local function sparkline(history: any?, key: string, color: string): ui.Node
    if type(history) ~= "table" or #history < 2 then return ui.text("24h 采样中", { size = 10, color = "text-weaker" }) end
    local values, lo, hi = {}, math.huge, -math.huge
    for _, s in ipairs(history) do
        local v = s and s[key]
        if type(v) == "number" then table.insert(values, v); if v < lo then lo = v end; if v > hi then hi = v end end
    end
    if #values < 2 then return ui.text("24h 采样中", { size = 10, color = "text-weaker" }) end
    if hi - lo < 0.05 then return ui.text("24h 稳定 · " .. fmt(hi), { size = 9, color = "text-weaker" }) end
    local span = math.max(0.25, hi - lo)
    local bars = {}
    for _, v in ipairs(values) do
        table.insert(bars, ui.box({ w = 3, h = 3 + ((v - lo) / span) * 27, grow = 1, radius = 1, fill = color }))
    end
    return ui.row({ gap = 1, h = 34, align = "end" }, bars)
end

local function shortDate(date: any?): string
    if type(date) ~= "string" then return "" end
    local parts = string.split(date, "-")
    if #parts >= 3 then return tostring(tonumber(parts[2]) or 0) .. "/" .. tostring(tonumber(parts[3]) or 0) end
    return ""
end

local function barChart(activity: any?, limit: number, color: string): ui.Node
    if type(activity) ~= "table" or #activity == 0 then return ui.text("暂无趋势数据", { size = 10, color = "text-weaker" }) end
    local n = math.min(limit, #activity)
    local values, hi = {}, 1
    for i = #activity - n + 1, #activity do
        local v = activity[i] and activity[i].steps or 0
        table.insert(values, { value = v, label = shortDate(activity[i] and activity[i].date) })
        if v > hi then hi = v end
    end
    local bars = {}
    for i, item in ipairs(values) do
        local v = item.value
        local showLabel = n <= 7 or i % 5 == 0
        table.insert(bars, ui.col({
            grow = 1, minW = 0, gap = 2, align = "center",
            help = string.format("%s  %d steps", item.label ~= "" and item.label or ("第 " .. tostring(i) .. " 天"), v),
        }, {
            ui.text(showLabel and compact(v) or "", { size = 9, color = "text-weaker" }),
            ui.box({ w = 10, h = 2 + (v / hi) * 64, radius = 2, fill = color }),
            ui.text(showLabel and item.label or "", { size = 9, color = "text-weaker" }),
        }))
    end
    return ui.row({ gap = 4, h = 110, align = "end", w = "full" }, bars)
end

local function priceOf(model: any?): { input: number, output: number, read: number, write: number }
    if type(model) ~= "table" then return { input = 0, output = 0, read = 0, write = 0 } end
    return {
        input = type(model.input) == "number" and model.input or 0,
        output = type(model.output) == "number" and model.output or 0,
        read = type(model.cacheRead) == "number" and model.cacheRead or 0,
        write = type(model.cacheWrite) == "number" and model.cacheWrite or 0,
    }
end

local function toMinutes(value: string): number
    local h, m = string.match(value, "(%d+):(%d+)")
    return (tonumber(h) or 0) * 60 + (tonumber(m) or 0)
end

local function isPeak(peak: any?, now: number): boolean
    if type(peak) ~= "table" or type(peak.windows) ~= "table" then return false end
    local ok, utc = pcall(function() return os.date("!*t", math.floor(now / 1000)) end)
    if not ok or type(utc) ~= "table" then return false end
    local day = (utc.wday or 1) - 1
    if type(peak.utcDays) == "table" and #peak.utcDays > 0 then
        local found = false
        for _, d in ipairs(peak.utcDays) do if d == day then found = true end end
        if not found then return false end
    end
    local minutes = (utc.hour or 0) * 60 + (utc.min or 0)
    for _, w in ipairs(peak.windows) do
        local s, e = toMinutes(tostring(w.start or "")), toMinutes(tostring(w["end"] or ""))
        if e >= s then
            if minutes >= s and minutes < e then return true end
        elseif minutes >= s or minutes < e then
            return true
        end
    end
    return false
end

local function priceFor(model: any?, contextTokens: number, now: number)
    local p = priceOf(model)
    if type(model) ~= "table" then return p end
    if type(model.tiers) == "table" then
        local best = -1
        for _, tier in ipairs(model.tiers) do
            if type(tier) == "table" and type(tier.contextGt) == "number" and contextTokens > tier.contextGt and tier.contextGt > best then
                best = tier.contextGt
                p.input = type(tier.input) == "number" and tier.input or p.input
                p.output = type(tier.output) == "number" and tier.output or p.output
                p.read = type(tier.cacheRead) == "number" and tier.cacheRead or p.read
                p.write = type(tier.cacheWrite) == "number" and tier.cacheWrite or p.write
            end
        end
    end
    if type(model.peak) == "table" and isPeak(model.peak, now) then
        local factor = type(model.peak.factor) == "number" and model.peak.factor or 1
        p.input *= factor
        p.output *= factor
        p.read *= factor
        p.write *= factor
    end
    return p
end

return plugin.defineWindow(function(ctx)
    local Server = ctx:GetService("Server")
    local Layout = ctx:GetService("Layout")
    local System = ctx:GetService("System")
    local changed = ctx:CreateSignal()

    local snapshot, today, week, month, yesterday, consoleUsage: any? = nil, nil, nil, nil, nil, nil
    local limits, catalog: any? = nil, nil
    local errorText: string? = nil
    local fetching = false
    local modelRange, modelScope, showCost, logsPage = "month", "all", true, 1
    local requestLogs: { any } = {}
    local dailySeries: { any } = {}
    local dailyLoaded = false
    local copyState = ""

    local function unpackResult(r: any): any?
        if r.ok and r.json then return r.json.data or r.json.output or r.json end
        return nil
    end

    local dailyLoading = false

    local function loadDailySeries()
        if dailyLoaded or dailyLoading then return end
        dailyLoading = true
        task.spawn(function()
            local rows, good = {}, 0
            for offset = -29, 0, 1 do
                local d = unpackResult(Server:RequestAsync("GET", dayPath(offset)))
                if type(d) == "table" then
                    local tv = tokens(d.tokens)
                    if tv > 0 then good += 1 end
                    local okDate, dt = pcall(function() return os.date("*t", dayStart(offset)) end)
                    local label = okDate and type(dt) == "table" and string.format("%d/%d", dt.month, dt.day) or ""
                    table.insert(rows, { steps = d.steps or 0, tokens = tv, date = label })
                end
            end
            dailySeries = rows
            dailyLoaded = good > 0
            dailyLoading = false
            changed:Fire()
        end)
    end

    local function refresh()
        if fetching then return end
        fetching = true
        task.spawn(function()
            local res = Server:RequestAsync("POST", USAGE_RPC, { input = {} })
            local rToday = Server:RequestAsync("GET", statsPath(0))
            local rWeek = Server:RequestAsync("GET", statsPath(-6))
            local rMonth = Server:RequestAsync("GET", statsPath(-29))
            local rYest = Server:RequestAsync("GET", statsPath(-1))
            local rLimits = Server:RequestAsync("GET", LIMITS_API)
            local rModels = Server:RequestAsync("POST", MODELS_RPC, { input = {} })
            local rSessions = Server:RequestAsync("GET", SESSION_API .. "?limit=3&order=desc")
            local rConsole = Server:RequestAsync("POST", CONSOLE_USAGE_RPC, { input = {} })
            fetching = false

            if res.ok and res.json then
                local data = res.json.output or res.json
                if data.connected then snapshot = data; errorText = nil
                else snapshot = nil; errorText = data.error or "未连接 OpenCode Go" end
            else
                snapshot = nil
                errorText = res.error or ("HTTP " .. tostring(res.status))
            end

            today = unpackResult(rToday)
            week = unpackResult(rWeek)
            month = unpackResult(rMonth)
            yesterday = unpackResult(rYest)
            limits = unpackResult(rLimits)
            consoleUsage = unpackResult(rConsole)

            local modelData = unpackResult(rModels)
            if type(modelData) == "table" and type(modelData.models) == "table" then
                local map = {}
                for _, item in ipairs(modelData.models) do if type(item.id) == "string" then map[item.id] = item end end
                catalog = map
            end

            local sessionData = unpackResult(rSessions)
            local logs = {}
            if type(sessionData) == "table" then
                for _, sess in ipairs(sessionData) do
                    if type(sess.id) == "string" then
                        local mr = Server:RequestAsync("GET", "/api/session/" .. sess.id .. "/message?type=assistant&limit=5&order=desc")
                        local md = unpackResult(mr)
                        if type(md) == "table" then
                            for _, msg in ipairs(md) do
                                local tm = type(msg.time) == "table" and msg.time or {}
                                table.insert(logs, {
                                    at = tm.created or 0,
                                    model = msg.model,
                                    tokens = msg.tokens,
                                    duration = (tm.completed or tm.streamed or 0) - (tm.created or 0),
                                })
                            end
                        end
                    end
                end
            end
            table.sort(logs, function(a, b) return a.at > b.at end)
            requestLogs = logs
            changed:Fire()
            if not dailyLoaded then loadDailySeries() end
        end)
    end

    refresh()
    loadDailySeries()
    task.spawn(function()
        while true do task.wait(REFRESH_SECONDS); refresh() end
    end)

    local function tokenBars(n: number): ui.Node
        if #dailySeries == 0 then return ui.text("逐日统计加载中…", { size = 10, color = "text-weaker" }) end
        local start = math.max(1, #dailySeries - n + 1)
        local values, hi = {}, 1
        for i = start, #dailySeries do
            local v = dailySeries[i] and dailySeries[i].tokens or 0
            table.insert(values, { value = v, label = dailySeries[i] and dailySeries[i].date or "" })
            if v > hi then hi = v end
        end
        local bars = {}
        for i, item in ipairs(values) do
            local showLabel = n <= 7 or i % 5 == 0
            table.insert(bars, ui.col({
                grow = 1, minW = 0, gap = 2, align = "center",
                help = item.label .. "  " .. compact(item.value) .. " tokens",
            }, {
                ui.text(showLabel and compact(item.value) or "", { size = 9, color = "text-weaker" }),
                ui.box({ w = 8, h = 2 + (item.value / hi) * 64, radius = 2, fill = "accent" }),
                ui.text(showLabel and item.label or "", { size = 9, color = "text-weaker" }),
            }))
        end
        return ui.row({ gap = 4, h = 110, align = "end", w = "full" }, bars)
    end

    local function open() Layout:TogglePanel("usage") end

    ctx:AddCommand({
        id = "usage",
        title = "查看 OpenCode Go 用量",
        keywords = "go quota usage 额度",
        slash = { name = "go-usage" },
        run = open,
    })

    ctx:AddSlot({
        id = "usage",
        at = "session.header",
        order = 40,
        render = function(view, _props)
            return view:Memo("go-slot", changed:Version(), function()
                local label = "Go ..."
                if snapshot then
                    label = `Go 5h {fmt(pct(snapshot.rolling and snapshot.rolling.percent))} · 周 {fmt(pct(snapshot.weekly and snapshot.weekly.percent))} · 月 {fmt(pct(snapshot.monthly and snapshot.monthly.percent))}`
                end
                return ui.button({ text = label, size = "small", onPress = view:Handler(open) })
            end)
        end,
    })

    ctx:AddPanel({
        id = "usage",
        title = "Go 用量",
        wide = true,
        render = function(view, _props)
            return view:Memo("go-usage", changed:Version(), function()
                if errorText then
                    return ui.col({ w = "full", pad = 14, gap = 10, radius = 12, fill = "surface-1", border = "border-weak" }, {
                        ui.text("OpenCode Go 用量", { size = 16, weight = "semibold" }),
                        ui.text(errorText, { size = 11, color = "status-danger", wrap = true }),
                        ui.button({ text = "刷新", size = "small", onPress = view:Handler(function() refresh() end) }),
                    })
                end
                if not snapshot then
                    return ui.col({ w = "full", pad = 14, gap = 10, radius = 12, fill = "surface-1", border = "border-weak" }, {
                        ui.text("OpenCode Go 用量", { size = 16, weight = "semibold" }),
                        ui.text("正在读取用量…", { size = 11, color = "text-weak" }),
                    })
                end

                local connected = snapshot.connected == true
                local children = {
                    ui.col({ w = "full", pad = 12, gap = 10, radius = 12, fill = "surface-2", border = "border-weak" }, {
                        ui.row({ gap = 8, w = "full", align = "center" }, {
                            ui.text("OpenCode Go 用量", { size = 16, weight = "semibold" }),
                            ui.box({ w = 7, h = 7, radius = 999, fill = connected and "status-success" or "status-danger" }),
                            ui.text(connected and "已连接" or "未连接", { size = 11, color = connected and "status-success" or "status-danger" }),
                        }),
                        ui.text("官方额度 + 本机 OpenCode 统计 · 每 " .. tostring(REFRESH_SECONDS) .. " 秒自动刷新", { size = 11, color = "text-weak" }),
                        ui.row({ gap = 6, w = "full", wrap = true }, {
                            ui.button({ text = "刷新", size = "small", onPress = view:Handler(function() refresh() end) }),
                            ui.button({
                                text = copyState == "ok" and "已复制" or "复制摘要",
                                size = "small",
                                onPress = view:Handler(function()
                                    local r = snapshot.rolling and snapshot.rolling.percent or 0
                                    local w = snapshot.weekly and snapshot.weekly.percent or 0
                                    local m = snapshot.monthly and snapshot.monthly.percent or 0
                                    local text = string.format("OpenCode Go 用量\n5h %.0f%% · 周 %.0f%% · 月 %.0f%%", pct(r), pct(w), pct(m))
                                    if today then
                                        text = text .. "\n今日 " .. tostring(today.steps or 0) .. " steps · " .. compact(tokens(today.tokens)) .. " tokens"
                                    end
                                    System:CopyText(text)
                                    copyState = "ok"
                                    changed:Fire()
                                    task.delay(1.6, function() copyState = ""; changed:Fire() end)
                                end),
                            }),
                            ui.button({ text = "打开 Console", size = "small", onPress = view:Handler(function() System:OpenExternal("https://opencode.ai/console") end) }),
                        }),
                    }),
                }

                local function quota(label: string, hint: string, rule: string, meter: any?, key: string, windowMs: number): ui.Node
                    local value = pct(meter and meter.percent)
                    local resetsAt = meter and meter.resetsAt
                    local left: number? = nil
                    if type(resetsAt) == "number" then
                        local ok, now = pcall(function() return os.time() * 1000 end)
                        if ok then left = resetsAt - now end
                    end
                    return ui.col({ grow = 1, minW = 0, pad = 12, gap = 8, radius = 12, fill = "surface-2", border = "border-weak" }, {
                        ui.row({ gap = 8, w = "full", justify = "between", align = "center" }, {
                            ui.col({ gap = 2, minW = 0 }, {
                                ui.text(label, { size = 13, weight = "semibold" }),
                                ui.text(hint, { size = 10, color = "text-weaker" }),
                            }),
                            ui.col({ gap = 3, align = "end" }, {
                                ui.metric({ value = value, text = fmt(value), size = 24, weight = "semibold", color = tone(value) }),
                                ui.text("剩余 " .. fmt(100 - value), { size = 10, color = "text-weaker" }),
                            }),
                        }),
                        progressBar(value),
                        ui.row({ gap = 8, w = "full", justify = "between" }, {
                            ui.text(rule, { size = 10, color = "text-weaker" }),
                            ui.text(trend(snapshot.history, key), { size = 10, color = "text-weaker" }),
                        }),
                        sparkline(snapshot.history, key, tone(value)),
                        ui.text("重置 · " .. duration(left), { size = 10, color = "text-weaker" }),
                        ui.text(forecast(meter, windowMs), { size = 10, color = "text-weaker" }),
                    })
                end

                if consoleUsage and consoleUsage.ok then
                    local total = type(consoleUsage.total) == "table" and consoleUsage.total or {}
                    table.insert(children, ui.row({ gap = 8, w = "full", align = "center" }, {
                        ui.text("官方工作区用量", { size = 13, weight = "semibold" }),
                        ui.text("Console Usage export · 近 30 天", { size = 11, color = "text-weak" }),
                    }))
                    table.insert(children, ui.row({ gap = 10, w = "full" }, {
                        tile("Cost", 0, money(type(total.cost) == "number" and total.cost or 0), "工作区真实成本"),
                        tile("Requests", type(total.requests) == "number" and total.requests or 0, tostring(type(total.requests) == "number" and total.requests or 0), "工作区请求数"),
                        tile("Tokens", type(total.tokens) == "number" and total.tokens or 0, compact(type(total.tokens) == "number" and total.tokens or 0), "工作区 tokens"),
                    }))
                end

                table.insert(children, ui.row({ gap = 10, w = "full" }, {
                    quota("5 小时窗口", "滚动窗口", "官方：月度额度的 20%", snapshot.rolling, "rolling", 5 * 3600000),
                    quota("本周", "每周额度", "官方：月度额度的 50%", snapshot.weekly, "weekly", 7 * 86400000),
                    quota("本月", "每月额度", "官方：100%", snapshot.monthly, "monthly", 30 * 86400000),
                }))

                local function section(title: string, hint: string): ui.Node
                    return ui.row({ gap = 8, w = "full", align = "center" }, {
                        ui.text(title, { size = 13, weight = "semibold" }),
                        ui.text(hint, { size = 11, color = "text-weak" }),
                    })
                end

                local function estimate(model: any?, data: any?): number
                    if type(model) ~= "table" or type(data) ~= "table" or type(data.tokens) ~= "table" then return 0 end
                    local t = data.tokens
                    local c = type(t.cache) == "table" and t.cache or {}
                    local ok, now = pcall(function() return os.time() * 1000 end)
                    if not ok then now = 0 end
                    local p = priceFor(model, (t.input or 0) + (c.read or 0), now)
                    return (((t.input or 0) * p.input + ((t.output or 0) + (t.reasoning or 0)) * p.output + (c.read or 0) * p.read + (c.write or 0) * p.write) / 1000000)
                end

                if today then
                    local delta: number? = nil
                    if yesterday then
                        local nowT, prevT = tokens(today.tokens), tokens(yesterday.tokens)
                        if prevT > 0 then delta = (nowT - prevT) / prevT * 100 end
                    end
                    local goSteps, estimated = 0, 0
                    if type(today.models) == "table" then
                        for _, item in ipairs(today.models) do
                            local m = item.model
                            if type(m) == "table" and m.providerID == "opencode-go" then goSteps += item.steps or 0 end
                            estimated += estimate(catalog and catalog[m and m.id or ""] or nil, item)
                        end
                    end
                    local cacheRead = type(today.tokens) == "table" and type(today.tokens.cache) == "table" and today.tokens.cache.read or 0
                    local toolCalls = type(today.tools) == "table" and type(today.tools.totals) == "table" and today.tools.totals.calls or 0
                    table.insert(children, section("今日概览", "本机 OpenCode 统计"))
                    table.insert(children, ui.row({ gap = 10, w = "full", wrap = true }, {
                        tile("Steps", today.steps or 0, tostring(today.steps or 0), "今日模型步数"),
                        tile("Prompts", today.prompts or 0, tostring(today.prompts or 0), "今日提交"),
                        tile("会话", today.sessions or 0, tostring(today.sessions or 0), "子代理 " .. tostring(today.subagents or 0)),
                        tile("Tokens", tokens(today.tokens), compact(tokens(today.tokens)), delta and string.format("较昨日 %s%.0f%%", delta >= 0 and "+" or "", delta) or "含缓存读取"),
                        tile("Go 请求", goSteps, tostring(goSteps), "今日 opencode-go"),
                        tile("估算消耗", estimated, money(estimated), "按公开价格表"),
                        tile("缓存读取", cacheRead, compact(cacheRead), "今日缓存命中"),
                        tile("工具调用", toolCalls, tostring(toolCalls), "今日"),
                    }))
                end

                table.insert(children, section("使用趋势", "本机 OpenCode 统计"))
                table.insert(children, ui.row({ gap = 14, w = "full" }, {
                    card("近 7 天 · Steps", { barChart(week and week.activity or nil, 7, "accent") }),
                    card("近 7 天 · Tokens", { tokenBars(7) }),
                }))
                table.insert(children, ui.row({ gap = 14, w = "full" }, {
                    card("近 30 天 · Steps", { barChart(month and month.activity or nil, 30, "accent") }),
                    card("近 30 天 · Tokens", { tokenBars(30) }),
                }))

                local modelStats = modelRange == "week" and week or month
                table.insert(children, section("按模型用量", "本机统计 · " .. (modelRange == "week" and "本周" or "本月") .. " · " .. tostring(modelStats and modelStats.steps or 0) .. " steps"))
                table.insert(children, ui.row({ gap = 6, w = "full", wrap = true }, {
                    ui.button({ text = "本周", size = "small", pressed = modelRange == "week", onPress = view:Handler(function() modelRange = "week"; changed:Fire() end) }),
                    ui.button({ text = "本月", size = "small", pressed = modelRange == "month", onPress = view:Handler(function() modelRange = "month"; changed:Fire() end) }),
                    ui.button({ text = "仅 Go 模型", size = "small", pressed = modelScope == "go", onPress = view:Handler(function() modelScope = "go"; changed:Fire() end) }),
                    ui.button({ text = "全部模型", size = "small", pressed = modelScope == "all", onPress = view:Handler(function() modelScope = "all"; changed:Fire() end) }),
                    ui.button({ text = showCost and "隐藏金额" or "显示金额", size = "small", onPress = view:Handler(function() showCost = not showCost; changed:Fire() end) }),
                }))

                local tableRows = {
                    ui.row({ gap = 8, w = "full", pad = 6 }, {
                        ui.text("模型", { size = 11, color = "text-weak", grow = 1, minW = 0 }),
                        ui.text("请求", { size = 11, color = "text-weak", w = 44 }),
                        ui.text("输入", { size = 11, color = "text-weak", w = 50 }),
                        ui.text("输出", { size = 11, color = "text-weak", w = 50 }),
                        ui.text("缓存读取", { size = 11, color = "text-weak", w = 56 }),
                        ui.text("估算", { size = 11, color = "text-weak", w = 54 }),
                    }),
                }
                local totalCost = 0
                if type(modelStats) == "table" and type(modelStats.models) == "table" then
                    for _, item in ipairs(modelStats.models) do
                        local m = item.model
                        local provider = type(m) == "table" and m.providerID or ""
                        if modelScope ~= "go" or provider == "opencode-go" then
                            local model = catalog and catalog[m and m.id or ""] or nil
                            local cost = estimate(model, item)
                            totalCost += cost
                            local t = item.tokens
                            local c = type(t) == "table" and type(t.cache) == "table" and t.cache or {}
                            local id = type(m) == "table" and tostring(m.id or "unknown") or "unknown"
                            local free = type(model) == "table" and model.free == true or string.find(id, "-free", 1, true) ~= nil
                            table.insert(tableRows, ui.col({ w = "full" }, {
                                ui.row({ gap = 8, w = "full", pad = 8 }, {
                                    ui.text(id .. (free and " · 免费" or ""), { size = 12, grow = 1, minW = 0, truncate = true }),
                                    ui.text(tostring(item.steps or 0), { size = 12, w = 44 }),
                                    ui.text(compact(type(t) == "table" and t.input or 0), { size = 12, w = 50 }),
                                    ui.text(compact(type(t) == "table" and t.output or 0), { size = 12, w = 50 }),
                                    ui.text(compact(c.read or 0), { size = 12, w = 56 }),
                                    ui.text(showCost and money(cost) or "—", { size = 12, w = 54 }),
                                }),
                                ui.box({ w = "full", h = 1, fill = "border-weak" }),
                            }))
                        end
                    end
                end
                table.insert(children, card((modelScope == "go" and "OpenCode Go 模型" or "全部模型") .. " · 共 " .. tostring(#tableRows - 1) .. " 个" .. (showCost and (" · 估算合计 " .. money(totalCost)) or ""), tableRows))

                if month then
                    local t = month.tools
                    local calls, succeeded, failed, unfinished = 0, 0, 0, 0
                    if type(t) == "table" and type(t.totals) == "table" then
                        calls = t.totals.calls or 0
                        succeeded = t.totals.succeeded or 0
                        failed = t.totals.failed or 0
                        unfinished = t.totals.unfinished or 0
                    end
                    local rate = calls > 0 and (succeeded / calls * 100) or 0
                    table.insert(children, section("工具与会话", "本机 OpenCode 统计"))
                    table.insert(children, ui.row({ gap = 10, w = "full", wrap = true }, {
                        tile("工具成功率", rate, string.format("%.1f%%", rate), "本月"),
                        tile("失败 / 未完成", failed + unfinished, tostring(failed) .. " / " .. tostring(unfinished), "本月工具调用"),
                        tile("活跃天数", month.activeDays or 0, tostring(month.activeDays or 0), "本月有使用"),
                        tile("连续使用", month.streak or 0, tostring(month.streak or 0), "当前连续"),
                        tile("会话 / 子代理", month.sessions or 0, tostring(month.sessions or 0) .. " / " .. tostring(month.subagents or 0), "本月"),
                        tile("Prompts", month.prompts or 0, tostring(month.prompts or 0), "本月提交"),
                    }))
                end

                local budgets = {}
                local budgetData = type(limits) == "table" and limits.data or nil
                if type(budgetData) == "table" and type(budgetData.budgets) == "table" then budgets = budgetData.budgets end
                if #budgets > 0 then
                    table.insert(children, section("Console 预算", "OpenCode Console"))
                    for _, b in ipairs(budgets) do
                        local limit, spent = b.limit or 0, b.spent or 0
                        local used = limit > 0 and math.min(100, spent / limit * 100) or 100
                        table.insert(children, card(tostring(b.name or b.id or "预算"), {
                            ui.row({ gap = 8, w = "full", justify = "between" }, {
                                ui.text(money(spent) .. " / " .. money(limit), { size = 12 }),
                            }),
                            progressBar(used),
                            ui.text("剩余 " .. money(math.max(0, limit - spent)), { size = 10, color = "text-weaker" }),
                        }))
                    end
                end

                table.insert(children, section("请求日志", "本机调用 · 最近 " .. tostring(#requestLogs) .. " 条 · 每页 10 条"))
                local totalPages = math.max(1, math.ceil(#requestLogs / 10))
                if logsPage > totalPages then logsPage = totalPages end
                local logRows = {
                    ui.row({ gap = 6, w = "full", pad = 6 }, {
                        ui.text("时间", { size = 11, color = "text-weak", w = 76 }),
                        ui.text("模型", { size = 11, color = "text-weak", grow = 1, minW = 0 }),
                        ui.text("Tokens", { size = 11, color = "text-weak", w = 50 }),
                        ui.text("耗时", { size = 11, color = "text-weak", w = 48 }),
                    }),
                }
                local first = (logsPage - 1) * 10 + 1
                for i = first, math.min(#requestLogs, first + 9) do
                    local log = requestLogs[i]
                    local model = type(log.model) == "table" and log.model or {}
                    local timeText = "—"
                    local ok, d = pcall(function()
                        if type(log.at) == "number" and log.at > 0 then return os.date("*t", math.floor(log.at / 1000)) end
                        return nil
                    end)
                    if ok and type(d) == "table" then timeText = string.format("%d/%d %02d:%02d", d.month, d.day, d.hour, d.min) end
                    table.insert(logRows, ui.col({ w = "full" }, {
                        ui.row({ gap = 6, w = "full", pad = 7 }, {
                            ui.text(timeText, { size = 11, w = 76, color = "text-weak" }),
                            ui.text(tostring(model.id or "unknown"), { size = 11, grow = 1, minW = 0, truncate = true }),
                            ui.text(compact(tokens(log.tokens)), { size = 11, w = 50 }),
                            ui.text(string.format("%.1fs", math.max(0, log.duration or 0) / 1000), { size = 11, w = 48 }),
                        }),
                        ui.box({ w = "full", h = 1, fill = "border-weak" }),
                    }))
                end
                table.insert(children, card("请求日志", logRows))
                if totalPages > 1 then
                    table.insert(children, ui.col({ w = "full", gap = 6, align = "center" }, {
                        ui.row({ gap = 8, align = "center" }, {
                            ui.button({ text = "上一页", size = "small", disabled = logsPage <= 1, onPress = view:Handler(function() logsPage = math.max(1, logsPage - 1); changed:Fire() end) }),
                            ui.text("第 " .. tostring(logsPage) .. " / " .. tostring(totalPages) .. " 页", { size = 10, color = "text-weaker" }),
                            ui.button({ text = "下一页", size = "small", disabled = logsPage >= totalPages, onPress = view:Handler(function() logsPage = math.min(totalPages, logsPage + 1); changed:Fire() end) }),
                        }),
                    }))
                end

                table.insert(children, ui.text("额度百分比来自 OpenCode Go 官方接口；今日、趋势、按模型数据来自本机 OpenCode 会话统计，只包含这台机器。", { size = 10, color = "text-weaker", wrap = true }))
                table.insert(children, ui.text("金额是按公开价格表估算的参考值，不能替代官方账单。", { size = 10, color = "text-weaker", wrap = true }))

                return ui.col({ w = "full", pad = 14, gap = 14, fill = "surface-1", scrollY = true }, children)
            end)
        end,
    })
end)
