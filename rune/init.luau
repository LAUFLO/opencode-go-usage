--!strict
local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

local REFRESH_SECONDS = 30
local USAGE_RPC = "/api/rpc/opencode-go-usage/get"
local MODELS_RPC = "/api/rpc/opencode-go-usage/models"
local STATS_API = "/api/experimental/session/stats"
local LIMITS_API = "/api/experimental/usage/limits"
local SESSION_API = "/api/session"

local LABEL = table.freeze({ size = 10, color = "text-weaker" })
local SUBTITLE = table.freeze({ size = 11, color = "text-weak" })
local HEADING = table.freeze({ size = 15, weight = "semibold" })
local SECTION = table.freeze({ size = 13, weight = "semibold" })

local function pct(value: any?): number
    if type(value) ~= "number" then return 0 end
    if value < 0 then return 0 end
    if value > 100 then return 100 end
    return value
end

local function tone(value: number): string
    if value >= 90 then return "status-danger" end
    if value >= 70 then return "status-warning" end
    return "status-success"
end

local function fmt(value: number): string
    return string.format("%d%%", math.floor(value + 0.5))
end

local function duration(ms: number?): string
    if type(ms) ~= "number" or ms <= 0 then return "即将重置" end
    local minutes = math.floor(ms / 60000)
    if minutes >= 1440 then
        return string.format("%d 天 %d 小时", math.floor(minutes / 1440), math.floor((minutes % 1440) / 60))
    end
    if minutes >= 60 then
        return string.format("%d 小时 %d 分钟", math.floor(minutes / 60), minutes % 60)
    end
    return string.format("%d 分钟", math.max(1, minutes))
end

local function tokens(value: any?): number
    if type(value) ~= "table" then return 0 end
    local cache = value.cache
    local read = type(cache) == "table" and cache.read or 0
    local write = type(cache) == "table" and cache.write or 0
    local n = 0
    for _, part in ipairs({ value.input, value.output, value.reasoning, read, write }) do
        if type(part) == "number" then n += part end
    end
    return n
end

local function compact(value: number): string
    if value >= 1000000000 then return string.format("%.2fB", value / 1000000000) end
    if value >= 1000000 then return string.format("%.2fM", value / 1000000) end
    if value >= 1000 then return string.format("%.1fK", value / 1000) end
    return tostring(value)
end

local function money(value: number): string
    if value <= 0 then return "$0.00" end
    if value < 0.01 then return string.format("$%.4f", value) end
    if value < 1 then return string.format("$%.3f", value) end
    return string.format("$%.2f", value)
end

local function trend(history: any?, key: string): string
    if type(history) ~= "table" or #history < 2 then return "24h 采样中" end
    local first = history[1] and history[1][key]
    local last = history[#history] and history[#history][key]
    if type(first) ~= "number" or type(last) ~= "number" then return "24h 采样中" end
    local diff = last - first
    return string.format("24h %s%.0f%%", diff >= 0 and "+" or "", diff)
end

local function forecast(meter: any?, windowMs: number): string
    if type(meter) ~= "table" then return "按当前速度 · 暂无消耗" end
    local value = pct(meter.percent)
    local resetsAt = meter.resetsAt
    if value <= 0 or type(resetsAt) ~= "number" then return "按当前速度 · 暂无消耗" end
    local ok, now = pcall(function() return os.time() * 1000 end)
    if not ok then return "按当前速度 · 暂无消耗" end
    local remainingMs = math.max(0, resetsAt - now)
    local elapsedMs = math.max(1, windowMs - remainingMs)
    local rate = value / elapsedMs
    if rate <= 0 then return "按当前速度 · 暂无消耗" end
    local msToFull = (100 - value) / rate
    if now + msToFull >= resetsAt then return "按当前速度 · 本周期不会用完" end
    return "按当前速度 · " .. duration(msToFull) .. "后用完"
end

local function statsPath(offset: number): string
    local ok, stamp = pcall(function()
        local d = os.date("*t")
        local from = os.time({ year = d.year, month = d.month, day = d.day + offset, hour = 0, min = 0, sec = 0 })
        local to = os.time()
        return STATS_API .. "?from=" .. tostring(from * 1000) .. "&to=" .. tostring(to * 1000) .. "&tools=summary"
    end)
    if ok and type(stamp) == "string" then return stamp end
    return STATS_API
end

local function card(title: string, children: { ui.Node }): ui.Node
    return ui.col({
        grow = 1,
        minW = 0,
        gap = 6,
        pad = 12,
        radius = 10,
        fill = "surface-2",
        border = "border-weak",
    }, {
        ui.text(title, LABEL),
        table.unpack(children),
    })
end

local function stat(label: string, value: number, text: string, hint: string): ui.Node
    return ui.col({ grow = 1, minW = 0, gap = 1 }, {
        ui.text(label, LABEL),
        ui.metric({ value = value, text = text, size = 15, weight = "semibold" }),
        ui.text(hint, { size = 9, color = "text-weaker" }),
    })
end

local function progress(value: number): ui.Node
    return ui.row({ w = "full", h = 8, radius = 999, fill = "surface-3", clip = true }, {
        ui.box({ grow = math.max(0.1, value), h = 8, fill = tone(value) }),
        ui.box({ grow = math.max(0.1, 100 - value), h = 8 }),
    })
end

local function sparkline(history: any?, key: string): ui.Node
    if type(history) ~= "table" or #history < 2 then return ui.text("24h 采样中", LABEL) end
    local values, lo, hi = {}, math.huge, -math.huge
    for _, sample in ipairs(history) do
        local v = sample and sample[key]
        if type(v) == "number" then
            table.insert(values, v)
            if v < lo then lo = v end
            if v > hi then hi = v end
        end
    end
    if #values < 2 then return ui.text("24h 采样中", LABEL) end
    local span = math.max(0.25, hi - lo)
    local bars = {}
    for _, v in ipairs(values) do
        table.insert(bars, ui.box({ w = 3, h = 2 + ((v - lo) / span) * 12, grow = 1, radius = 1, fill = tone(pct(hi)) }))
    end
    return ui.row({ gap = 1, h = 16, align = "end" }, bars)
end

local function barChart(activity: any?, limit: number, color: string): ui.Node
    if type(activity) ~= "table" or #activity == 0 then return ui.text("暂无趋势数据", LABEL) end
    local n = math.min(limit, #activity)
    local values, hi = {}, 1
    for i = #activity - n + 1, #activity do
        local v = activity[i] and activity[i].steps or 0
        table.insert(values, v)
        if v > hi then hi = v end
    end
    local bars = {}
    for _, v in ipairs(values) do
        table.insert(bars, ui.col({ grow = 1, minW = 0, align = "center" }, {
            ui.box({ w = 10, h = 2 + (v / hi) * 46, radius = 2, fill = color }),
        }))
    end
    return ui.row({ gap = 4, h = 58, align = "end", w = "full" }, bars)
end

local function priceOf(model: any?): { input: number, output: number, cache: number }
    if type(model) ~= "table" then return { input = 0, output = 0, cache = 0 } end
    local text = model.cost
    text = type(text) == "table" and text.text or nil
    if type(text) ~= "table" then return { input = 0, output = 0, cache = 0 } end
    local input = type(text.input) == "table" and text.input or {}
    local cache = type(input.cache) == "table" and input.cache or {}
    return {
        input = type(input.price) == "number" and input.price or 0,
        output = type(text.output) == "table" and type(text.output.price) == "number" and text.output.price or 0,
        cache = type(cache.read) == "number" and cache.read or 0,
    }
end

return plugin.defineWindow(function(ctx)
    local Server = ctx:GetService("Server")
    local Layout = ctx:GetService("Layout")
    local changed = ctx:CreateSignal()

    local snapshot, today, week, month, yesterday: any? = nil, nil, nil, nil, nil
    local limits, catalog: any? = nil, nil
    local errorText: string? = nil
    local fetching = false
    local modelRange = "month"
    local modelScope = "all"
    local showCost = true
    local logsPage = 1
    local requestLogs: { any } = {}

    local function refresh()
        if fetching then return end
        fetching = true
        task.spawn(function()
            local res = Server:RequestAsync("POST", USAGE_RPC, { input = {} })
            local todayRes = Server:RequestAsync("GET", statsPath(0))
            local weekRes = Server:RequestAsync("GET", statsPath(-6))
            local monthRes = Server:RequestAsync("GET", statsPath(-29))
            local yestRes = Server:RequestAsync("GET", statsPath(-1))
            local limitsRes = Server:RequestAsync("GET", LIMITS_API)
            local modelsRes = Server:RequestAsync("POST", MODELS_RPC, { input = {} })
            local sessionRes = Server:RequestAsync("GET", SESSION_API .. "?limit=3&order=desc")
            fetching = false

            local function unpackResult(r: any): any?
                if r.ok and r.json then return r.json.data or r.json.output or r.json end
                return nil
            end

            local sessionData = unpackResult(sessionRes)
            local newLogs = {}
            if type(sessionData) == "table" then
                for _, sess in ipairs(sessionData) do
                    if type(sess.id) == "string" then
                        local mr = Server:RequestAsync("GET", "/api/session/" .. sess.id .. "/message?type=assistant&limit=5&order=desc")
                        local md = unpackResult(mr)
                        if type(md) == "table" then
                            for _, msg in ipairs(md) do
                                local tm = type(msg.time) == "table" and msg.time or {}
                                table.insert(newLogs, {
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
            table.sort(newLogs, function(a, b) return a.at > b.at end)
            requestLogs = newLogs

            if res.ok and res.json then
                local data = res.json.output or res.json
                if data.connected then
                    snapshot = data
                    errorText = nil
                else
                    snapshot = nil
                    errorText = data.error or "未连接 OpenCode Go"
                end
            else
                snapshot = nil
                errorText = res.error or ("HTTP " .. tostring(res.status))
            end

            today = unpackResult(todayRes)
            week = unpackResult(weekRes)
            month = unpackResult(monthRes)
            yesterday = unpackResult(yestRes)
            limits = unpackResult(limitsRes)
            local modelData = unpackResult(modelsRes)
            if type(modelData) == "table" and type(modelData.models) == "table" then
                local map = {}
                for _, item in ipairs(modelData.models) do
                    if type(item.id) == "string" then map[item.id] = item end
                end
                catalog = map
            end
            changed:Fire()
        end)
    end

    refresh()
    task.spawn(function()
        while true do
            task.wait(REFRESH_SECONDS)
            refresh()
        end
    end)

    local function open()
        Layout:TogglePanel("usage")
    end

    ctx:AddCommand({
        id = "usage",
        title = "查看 OpenCode Go 用量",
        description = "Open the Go quota panel",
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
                    local r = snapshot.rolling and snapshot.rolling.percent
                    local w = snapshot.weekly and snapshot.weekly.percent
                    local m = snapshot.monthly and snapshot.monthly.percent
                    label = `Go 5h {fmt(pct(r))} · 周 {fmt(pct(w))} · 月 {fmt(pct(m))}`
                end
                return ui.button({ text = label, size = "small", onPress = view:Handler(open) })
            end)
        end,
    })

    ctx:AddPanel({
        id = "usage",
        title = "Go 用量",
        description = "OpenCode Go quota and local usage",
        wide = true,
        render = function(view, _props)
            return view:Memo("go-usage", changed:Version(), function()
                if errorText then
                    return ui.col({ w = "full", pad = 16, gap = 10, fill = "surface-1" }, {
                        ui.text("OpenCode Go 用量", HEADING),
                        ui.text(errorText, SUBTITLE, { color = "status-danger", wrap = true }),
                        ui.button({ text = "刷新", size = "small", onPress = view:Handler(function() refresh() end) }),
                    })
                end
                if not snapshot then
                    return ui.col({ w = "full", pad = 16, gap = 8, fill = "surface-1" }, {
                        ui.text("OpenCode Go 用量", HEADING),
                        ui.text("正在读取用量…", SUBTITLE),
                    })
                end

                local connected = snapshot.connected == true
                local children = {
                    ui.col({ w = "full", gap = 8, pad = 12, radius = 10, fill = "surface-2", border = "border-weak" }, {
                        ui.row({ gap = 8, w = "full", align = "center" }, {
                            ui.text("OpenCode Go 用量", HEADING),
                            ui.text(connected and "● 已连接" or "● 未连接", {
                                size = 11,
                                color = connected and "status-success" or "status-danger",
                            }),
                        }),
                        ui.text("官方额度 + 本机 OpenCode 统计 · 每 " .. tostring(REFRESH_SECONDS) .. " 秒刷新", SUBTITLE),
                        ui.row({ gap = 8, w = "full" }, {
                            ui.button({ text = "刷新", size = "small", onPress = view:Handler(function() refresh() end) }),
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
                    return card(label .. " · " .. hint, {
                        ui.row({ gap = 8, w = "full", align = "center" }, {
                            ui.metric({ value = value, text = fmt(value), size = 20, weight = "semibold", color = tone(value) }),
                            ui.text("剩余 " .. fmt(100 - value), LABEL),
                        }),
                        progress(value),
                        ui.text(rule .. "  ·  " .. trend(snapshot.history, key), LABEL),
                        sparkline(snapshot.history, key),
                        ui.text("重置 · " .. duration(left), LABEL),
                        ui.text(forecast(meter, windowMs), LABEL),
                    })
                end

                table.insert(children, ui.row({ gap = 8, w = "full" }, {
                    quota("5 小时窗口", "滚动窗口", "官方：月度额度的 20%", snapshot.rolling, "rolling", 5 * 3600000),
                    quota("本周", "每周额度", "官方：月度额度的 50%", snapshot.weekly, "weekly", 7 * 86400000),
                    quota("本月", "每月额度", "官方：100%", snapshot.monthly, "monthly", 30 * 86400000),
                }))

                local function estimate(model: any?, data: any?): number
                    if type(model) ~= "table" or type(data) ~= "table" then return 0 end
                    local t = data.tokens
                    if type(t) ~= "table" then return 0 end
                    local cache = type(t.cache) == "table" and t.cache or {}
                    local input = type(model.input) == "number" and model.input or 0
                    local output = type(model.output) == "number" and model.output or 0
                    local cr = type(model.cacheRead) == "number" and model.cacheRead or 0
                    local cw = type(model.cacheWrite) == "number" and model.cacheWrite or 0
                    return (((t.input or 0) * input + ((t.output or 0) + (t.reasoning or 0)) * output + (cache.read or 0) * cr + (cache.write or 0) * cw) / 1000000)
                end

                if today then
                    local delta: number? = nil
                    if yesterday then
                        local nowTokens = tokens(today.tokens)
                        local prevTokens = tokens(yesterday.tokens)
                        if prevTokens > 0 then delta = (nowTokens - prevTokens) / prevTokens * 100 end
                    end
                    local goSteps = 0
                    local estimated = 0
                    if type(today.models) == "table" then
                        for _, item in ipairs(today.models) do
                            local m = item and item.model
                            if type(m) == "table" and m.providerID == "opencode-go" then
                                goSteps += item.steps or 0
                            end
                            estimated += estimate(catalog and catalog[m and m.id or ""] or nil, item)
                        end
                    end
                    local cacheRead = type(today.tokens) == "table" and type(today.tokens.cache) == "table" and today.tokens.cache.read or 0
                    local toolCalls = type(today.tools) == "table" and type(today.tools.totals) == "table" and today.tools.totals.calls or 0
                    table.insert(children, ui.text("今日概览", SECTION))
                    table.insert(children, card("本机 OpenCode 统计", {
                        ui.row({ gap = 8, w = "full", wrap = true }, {
                            stat("Steps", today.steps or 0, tostring(today.steps or 0), "今日模型步数"),
                            stat("Prompts", today.prompts or 0, tostring(today.prompts or 0), "今日提交"),
                            stat("会话", today.sessions or 0, tostring(today.sessions or 0), "子代理 " .. tostring(today.subagents or 0)),
                            stat("Tokens", tokens(today.tokens), compact(tokens(today.tokens)), delta and string.format("较昨日 %s%.0f%%", delta >= 0 and "+" or "", delta) or "含缓存读取"),
                            stat("Go 请求", goSteps, tostring(goSteps), "今日 opencode-go"),
                            stat("估算消耗", estimated, money(estimated), "按公开基础价"),
                            stat("缓存读取", cacheRead, compact(cacheRead), "今日缓存命中"),
                            stat("工具调用", toolCalls, tostring(toolCalls), "今日"),
                        }),
                    }))
                end

                table.insert(children, ui.text("使用趋势", SECTION))
                table.insert(children, ui.row({ gap = 8, w = "full" }, {
                    card("近 7 天 · Steps", { barChart(week and week.activity or nil, 7, "accent") }),
                    card("近 7 天 · Tokens", {
                        ui.text(week and compact(tokens(week.tokens)) or "—", { size = 20, weight = "semibold" }),
                        ui.text("近 7 天合计", LABEL),
                    }),
                }))
                table.insert(children, ui.row({ gap = 8, w = "full" }, {
                    card("近 30 天 · Steps", { barChart(month and month.activity or nil, 30, "accent") }),
                    card("近 30 天 · Tokens", {
                        ui.text(month and compact(tokens(month.tokens)) or "—", { size = 20, weight = "semibold" }),
                        ui.text("近 30 天合计", LABEL),
                    }),
                }))

                local modelStats = modelRange == "week" and week or month
                table.insert(children, ui.text("按模型用量", SECTION))
                table.insert(children, ui.row({ gap = 6, w = "full", wrap = true }, {
                    ui.button({ text = modelRange == "week" and "本周 ●" or "本周", size = "small", onPress = view:Handler(function() modelRange = "week"; changed:Fire() end) }),
                    ui.button({ text = modelRange == "month" and "本月 ●" or "本月", size = "small", onPress = view:Handler(function() modelRange = "month"; changed:Fire() end) }),
                    ui.button({ text = modelScope == "go" and "仅 Go ●" or "仅 Go", size = "small", onPress = view:Handler(function() modelScope = "go"; changed:Fire() end) }),
                    ui.button({ text = modelScope == "all" and "全部 ●" or "全部", size = "small", onPress = view:Handler(function() modelScope = "all"; changed:Fire() end) }),
                    ui.button({ text = showCost and "隐藏金额" or "显示金额", size = "small", onPress = view:Handler(function() showCost = not showCost; changed:Fire() end) }),
                }))

                local modelRows = {}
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
                            local cache = type(t) == "table" and type(t.cache) == "table" and t.cache or {}
                            local id = type(m) == "table" and tostring(m.id or "unknown") or "unknown"
                            local free = type(model) == "table" and model.free == true or string.find(id, "-free", 1, true) ~= nil
                            table.insert(modelRows, ui.row({ gap = 6, w = "full" }, {
                                ui.text(id .. (free and " · 免费" or ""), { size = 10, grow = 1, minW = 0, truncate = true }),
                                ui.text(tostring(item.steps or 0), { size = 10, w = 40 }),
                                ui.text(compact(type(t) == "table" and t.input or 0), { size = 10, w = 48 }),
                                ui.text(compact(type(t) == "table" and t.output or 0), { size = 10, w = 48 }),
                                ui.text(compact(cache.read or 0), { size = 10, w = 48 }),
                                ui.text(showCost and money(cost) or "—", { size = 10, w = 56 }),
                            }))
                        end
                    end
                end
                table.insert(children, card("本机统计 · 共 " .. tostring(#modelRows) .. " 个" .. (showCost and (" · 估算合计 " .. money(totalCost)) or ""), modelRows))

                if month then
                    local tools = month.tools
                    local calls, succeeded, failed, unfinished = 0, 0, 0, 0
                    if type(tools) == "table" and type(tools.totals) == "table" then
                        calls = tools.totals.calls or 0
                        succeeded = tools.totals.succeeded or 0
                        failed = tools.totals.failed or 0
                        unfinished = tools.totals.unfinished or 0
                    end
                    local rate = calls > 0 and (succeeded / calls * 100) or 0
                    table.insert(children, ui.text("工具与会话", SECTION))
                    table.insert(children, card("本机 OpenCode 统计", {
                        ui.row({ gap = 8, w = "full", wrap = true }, {
                            stat("工具成功率", rate, string.format("%.1f%%", rate), "本月"),
                            stat("失败 / 未完成", failed + unfinished, tostring(failed) .. " / " .. tostring(unfinished), "本月"),
                            stat("活跃天数", month.activeDays or 0, tostring(month.activeDays or 0), "本月有使用"),
                            stat("连续使用", month.streak or 0, tostring(month.streak or 0), "当前连续"),
                            stat("会话 / 子代理", month.sessions or 0, tostring(month.sessions or 0) .. " / " .. tostring(month.subagents or 0), "本月"),
                            stat("Prompts", month.prompts or 0, tostring(month.prompts or 0), "本月提交"),
                        }),
                    }))
                end

                local budgetRows = {}
                local budgetData = type(limits) == "table" and limits.data or nil
                if type(budgetData) == "table" and type(budgetData.budgets) == "table" then
                    for _, budget in ipairs(budgetData.budgets) do
                        local limit = budget.limit or 0
                        local spent = budget.spent or 0
                        local used = limit > 0 and math.min(100, spent / limit * 100) or 100
                        table.insert(budgetRows, ui.col({ w = "full", gap = 4 }, {
                            ui.row({ gap = 8, w = "full", justify = "between" }, {
                                ui.text(tostring(budget.name or budget.id or "预算"), { size = 11 }),
                                ui.text(money(spent) .. " / " .. money(limit), { size = 11, color = "text-weak" }),
                            }),
                            progress(used),
                            ui.text("剩余 " .. money(math.max(0, limit - spent)), LABEL),
                        }))
                    end
                end
                if #budgetRows > 0 then
                    table.insert(children, ui.text("Console 预算", SECTION))
                    table.insert(children, card("工作区预算", budgetRows))
                end

                table.insert(children, ui.text("请求日志", SECTION))
                local pageSize = 10
                local totalPages = math.max(1, math.ceil(#requestLogs / pageSize))
                if logsPage > totalPages then logsPage = totalPages end
                local logRows = {}
                local startIndex = (logsPage - 1) * pageSize + 1
                for i = startIndex, math.min(#requestLogs, startIndex + pageSize - 1) do
                    local log = requestLogs[i]
                    local model = type(log.model) == "table" and log.model or {}
                    local timeText = "—"
                    local ok, d = pcall(function()
                        if type(log.at) == "number" and log.at > 0 then
                            return os.date("*t", math.floor(log.at / 1000))
                        end
                        return nil
                    end)
                    if ok and type(d) == "table" then
                        timeText = string.format("%d/%d %02d:%02d", d.month, d.day, d.hour, d.min)
                    end
                    table.insert(logRows, ui.row({ gap = 6, w = "full" }, {
                        ui.text(timeText, { size = 10, w = 76, color = "text-weak" }),
                        ui.text(tostring(model.id or "unknown"), { size = 10, grow = 1, minW = 0, truncate = true }),
                        ui.text(compact(tokens(log.tokens)), { size = 10, w = 50 }),
                        ui.text(string.format("%.1fs", math.max(0, log.duration or 0) / 1000), { size = 10, w = 48 }),
                    }))
                end
                table.insert(children, card("本机调用 · 最近 " .. tostring(#requestLogs) .. " 条", logRows))
                if totalPages > 1 then
                    table.insert(children, ui.row({ gap = 8, w = "full", justify = "center" }, {
                        ui.button({ text = "上一页", size = "small", disabled = logsPage <= 1, onPress = view:Handler(function() logsPage = math.max(1, logsPage - 1); changed:Fire() end) }),
                        ui.text("第 " .. tostring(logsPage) .. " / " .. tostring(totalPages) .. " 页", LABEL),
                        ui.button({ text = "下一页", size = "small", disabled = logsPage >= totalPages, onPress = view:Handler(function() logsPage = math.min(totalPages, logsPage + 1); changed:Fire() end) }),
                    }))
                end

                table.insert(children, ui.text("额度百分比来自 OpenCode Go 官方接口；其余数据来自本机 OpenCode 会话统计，只包含这台机器。", LABEL))
                table.insert(children, ui.text("金额是按公开价格表估算的参考值，不能替代官方账单。", LABEL))
                table.insert(children, ui.button({
                    text = "刷新",
                    size = "small",
                    onPress = view:Handler(function() refresh() end),
                }))

                return ui.col({ w = "full", pad = 16, gap = 12, fill = "surface-1", scrollY = true }, children)
            end)
        end,
    })
end)
