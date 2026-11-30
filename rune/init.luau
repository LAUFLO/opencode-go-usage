--!strict
local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

local REFRESH_SECONDS = 30
local USAGE_RPC = "/api/rpc/opencode-go-usage/get"
local STATS_API = "/api/experimental/session/stats"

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

local function trend(history: any?, key: string): string
    if type(history) ~= "table" or #history < 2 then return "24h 采样中" end
    local first = history[1] and history[1][key]
    local last = history[#history] and history[#history][key]
    if type(first) ~= "number" or type(last) ~= "number" then return "24h 采样中" end
    local diff = last - first
    return string.format("24h %s%.0f%%", diff >= 0 and "+" or "", diff)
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

local function metric(label: string, value: number, text: string): ui.Node
    return ui.col({ grow = 1, minW = 0, gap = 2 }, {
        ui.text(label, LABEL),
        ui.metric({ value = value, text = text, size = 15, weight = "semibold" }),
    })
end

local function sparkline(history: any?, key: string): ui.Node
    if type(history) ~= "table" or #history < 2 then return ui.text("24h 采样中", LABEL) end
    local values = {}
    local lo, hi = math.huge, -math.huge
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
        local h = 2 + ((v - lo) / span) * 12
        table.insert(bars, ui.box({ w = 4, h = h, grow = 1, radius = 1, fill = "accent" }))
    end
    return ui.row({ gap = 1, h = 16, align = "end" }, bars)
end

local function barChart(activity: any?, limit: number): ui.Node
    if type(activity) ~= "table" or #activity == 0 then return ui.text("暂无趋势数据", LABEL) end
    local n = math.min(limit, #activity)
    local values = {}
    local hi = 1
    for i = #activity - n + 1, #activity do
        local v = activity[i] and activity[i].steps or 0
        table.insert(values, v)
        if v > hi then hi = v end
    end
    local bars = {}
    for _, v in ipairs(values) do
        local h = 2 + (v / hi) * 46
        table.insert(bars, ui.col({ grow = 1, minW = 0, align = "center" }, {
            ui.box({ w = 10, h = h, radius = 2, fill = "accent" }),
        }))
    end
    return ui.row({ gap = 4, h = 58, align = "end", w = "full" }, bars)
end

return plugin.defineWindow(function(ctx)
    local Server = ctx:GetService("Server")
    local Layout = ctx:GetService("Layout")
    local changed = ctx:CreateSignal()

    local snapshot: any? = nil
    local today: any? = nil
    local week: any? = nil
    local month: any? = nil
    local errorText: string? = nil
    local fetching = false

    local function refresh()
        if fetching then return end
        fetching = true
        task.spawn(function()
            local res = Server:RequestAsync("POST", USAGE_RPC, { input = {} })
            local todayRes = Server:RequestAsync("GET", statsPath(0))
            local weekRes = Server:RequestAsync("GET", statsPath(-6))
            local monthRes = Server:RequestAsync("GET", statsPath(-29))
            fetching = false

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

            local function unpackStats(r: any): any?
                if r.ok and r.json then return r.json.data or r.json end
                return nil
            end
            today = unpackStats(todayRes)
            week = unpackStats(weekRes)
            month = unpackStats(monthRes)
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

                local function quota(label: string, meter: any?, key: string, rule: string): ui.Node
                    local value = pct(meter and meter.percent)
                    local resetsAt = meter and meter.resetsAt
                    local left: number? = nil
                    if type(resetsAt) == "number" then
                        local ok, now = pcall(function() return os.time() * 1000 end)
                        if ok then left = resetsAt - now end
                    end
                    local remaining = 100 - value
                    return card(label, {
                        ui.row({ gap = 8, w = "full", align = "center" }, {
                            ui.metric({ value = value, text = fmt(value), size = 20, weight = "semibold", color = tone(value) }),
                            ui.text("剩余 " .. fmt(remaining), LABEL),
                        }),
                        ui.text(rule, LABEL),
                        sparkline(snapshot.history, key),
                        ui.text("重置 · " .. duration(left), LABEL),
                        ui.text(trend(snapshot.history, key), LABEL),
                    })
                end

                local children = {
                    ui.text("OpenCode Go 用量", HEADING),
                    ui.text("官方额度 + 本机 OpenCode 统计 · 每 30 秒刷新", SUBTITLE),
                    ui.row({ gap = 8, w = "full" }, {
                        quota("5 小时窗口", snapshot.rolling, "rolling", "月度额度的 20%"),
                        quota("本周", snapshot.weekly, "weekly", "月度额度的 50%"),
                        quota("本月", snapshot.monthly, "monthly", "月度额度的 100%"),
                    }),
                }

                if today then
                    local goSteps = 0
                    if type(today.models) == "table" then
                        for _, item in ipairs(today.models) do
                            local m = item and item.model
                            if type(m) == "table" and m.providerID == "opencode-go" then
                                goSteps += item.steps or 0
                            end
                        end
                    end
                    table.insert(children, ui.text("今日概览", SECTION))
                    table.insert(children, card("本机统计", {
                        ui.row({ gap = 10, w = "full", wrap = true }, {
                            metric("Steps", today.steps or 0, tostring(today.steps or 0)),
                            metric("Prompts", today.prompts or 0, tostring(today.prompts or 0)),
                            metric("会话", today.sessions or 0, tostring(today.sessions or 0)),
                            metric("Tokens", tokens(today.tokens), compact(tokens(today.tokens))),
                            metric("Go 请求", goSteps, tostring(goSteps)),
                            metric("缓存读取", (type(today.tokens) == "table" and type(today.tokens.cache) == "table" and today.tokens.cache.read or 0), compact(type(today.tokens) == "table" and type(today.tokens.cache) == "table" and today.tokens.cache.read or 0)),
                        }),
                    }))
                end

                if week then
                    table.insert(children, ui.text("使用趋势", SECTION))
                    table.insert(children, card("近 7 天 · Steps", {
                        barChart(week.activity, 7),
                    }))
                end

                if month then
                    if type(month.models) == "table" and #month.models > 0 then
                        table.insert(children, ui.text("按模型用量", SECTION))
                        local rows = {}
                        for i = 1, math.min(10, #month.models) do
                            local item = month.models[i]
                            local model = type(item.model) == "table" and item.model or {}
                            table.insert(rows, ui.row({ gap = 8, w = "full" }, {
                                ui.text(tostring(model.id or "unknown"), { size = 11, grow = 1, minW = 0, truncate = true }),
                                ui.text(tostring(item.steps or 0) .. " 请求", { size = 11, color = "text-weak" }),
                            }))
                        end
                        table.insert(children, card("本月 · 本机统计", rows))
                    end

                    local tools = month.tools
                    local calls, succeeded = 0, 0
                    if type(tools) == "table" and type(tools.totals) == "table" then
                        calls = tools.totals.calls or 0
                        succeeded = tools.totals.succeeded or 0
                    end
                    local rate = calls > 0 and (succeeded / calls * 100) or 0
                    table.insert(children, ui.text("工具与会话", SECTION))
                    table.insert(children, card("本月 · 本机统计", {
                        ui.row({ gap = 10, w = "full", wrap = true }, {
                            metric("工具成功率", rate, string.format("%.1f%%", rate)),
                            metric("活跃天数", month.activeDays or 0, tostring(month.activeDays or 0)),
                            metric("连续使用", month.streak or 0, tostring(month.streak or 0)),
                            metric("会话 / 子代理", month.sessions or 0, tostring(month.sessions or 0) .. " / " .. tostring(month.subagents or 0)),
                        }),
                    }))
                end

                table.insert(children, ui.text("额度百分比来自 OpenCode Go 官方接口；其余数据来自本机 OpenCode 会话统计。", LABEL))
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
