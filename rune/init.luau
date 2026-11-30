--!strict
local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

local REFRESH_SECONDS = 10
local USAGE_RPC = "/api/rpc/opencode-go-usage/get"
local STATS_API = "/api/experimental/session/stats"

local LABEL = table.freeze({ size = 10, color = "text-weaker" })
local SUBTITLE = table.freeze({ size = 11, color = "text-weak" })
local HEADING = table.freeze({ size = 15, weight = "semibold" })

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

local function panelCard(title: string, children: { ui.Node }): ui.Node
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
        ui.metric({ value = value, text = text, size = 16, weight = "semibold" }),
    })
end

return plugin.defineWindow(function(ctx)
    local Server = ctx:GetService("Server")
    local Layout = ctx:GetService("Layout")
    local changed = ctx:CreateSignal()

    local snapshot: any? = nil
    local stats: any? = nil
    local errorText: string? = nil
    local fetching = false

    local function refresh()
        if fetching then return end
        fetching = true
        task.spawn(function()
            local res = Server:RequestAsync("POST", USAGE_RPC, { input = {} })
            local sres = Server:RequestAsync("GET", STATS_API)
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
            if sres.ok and sres.json then
                stats = sres.json.data or sres.json
            else
                stats = nil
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

    ctx:AddTitlebarItem({
        id = "usage",
        show = function()
            if not snapshot then
                return { label = "Go ...", title = "查看 OpenCode Go 用量", icon = "blank" }
            end
            local rolling = snapshot.rolling and snapshot.rolling.percent
            local weekly = snapshot.weekly and snapshot.weekly.percent
            local monthly = snapshot.monthly and snapshot.monthly.percent
            return {
                label = `Go 5h {fmt(pct(rolling))} · 周 {fmt(pct(weekly))} · 月 {fmt(pct(monthly))}`,
                title = "查看 OpenCode Go 用量",
                icon = "blank",
            }
        end,
        run = open,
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

                local function quota(label: string, meter: any?, key: string): ui.Node
                    local value = pct(meter and meter.percent)
                    local resetsAt = meter and meter.resetsAt
                    local left: number? = nil
                    if type(resetsAt) == "number" then
                        local ok, now = pcall(function() return os.time() * 1000 end)
                        if ok then left = resetsAt - now end
                    end
                    return panelCard(label, {
                        ui.metric({ value = value, text = fmt(value), size = 20, weight = "semibold", color = tone(value) }),
                        ui.text("重置 · " .. duration(left), LABEL),
                        ui.text(trend(snapshot.history, key), LABEL),
                    })
                end

                local children = {
                    ui.text("OpenCode Go 用量", HEADING),
                    ui.text("官方额度 · 每 10 秒刷新", SUBTITLE),
                    ui.row({ gap = 8, w = "full" }, {
                        quota("5 小时窗口", snapshot.rolling, "rolling"),
                        quota("本周", snapshot.weekly, "weekly"),
                        quota("本月", snapshot.monthly, "monthly"),
                    }),
                }

                if stats then
                    table.insert(children, panelCard("今日概览 · 本机统计", {
                        ui.row({ gap = 12, w = "full" }, {
                            metric("Steps", stats.steps or 0, tostring(stats.steps or 0)),
                            metric("Prompts", stats.prompts or 0, tostring(stats.prompts or 0)),
                            metric("会话", stats.sessions or 0, tostring(stats.sessions or 0)),
                            metric("Tokens", tokens(stats.tokens), compact(tokens(stats.tokens))),
                        }),
                    }))

                    if type(stats.models) == "table" and #stats.models > 0 then
                        local rows = {}
                        local count = math.min(8, #stats.models)
                        for i = 1, count do
                            local item = stats.models[i]
                            local model = type(item.model) == "table" and item.model or {}
                            table.insert(rows, ui.row({ gap = 8, w = "full" }, {
                                ui.text(tostring(model.id or "unknown"), { size = 11, grow = 1, minW = 0, truncate = true }),
                                ui.text(tostring(item.steps or 0) .. " 请求", { size = 11, color = "text-weak" }),
                            }))
                        end
                        table.insert(children, panelCard("按模型用量 · 本机统计", rows))
                    end
                end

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
