--!strict
local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

local REFRESH_SECONDS = 10
local USAGE_RPC = "/api/rpc/opencode-go-usage/get"
local STATS_API = "/api/experimental/session/stats"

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
            if not snapshot then return nil end
            local rolling = snapshot.rolling and snapshot.rolling.percent
            local weekly = snapshot.weekly and snapshot.weekly.percent
            local monthly = snapshot.monthly and snapshot.monthly.percent
            return {
                label = `Go 5h {fmt(pct(rolling))} · 周 {fmt(pct(weekly))} · 月 {fmt(pct(monthly))}`,
                title = "查看 OpenCode Go 用量",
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
                        ui.text("OpenCode Go 用量", { size = 15, weight = "semibold" }),
                        ui.text(errorText, { size = 12, color = "status-danger", wrap = true }),
                        ui.button({
                            text = "刷新",
                            size = "small",
                            onPress = view:Handler(function() refresh() end),
                        }),
                    })
                end

                if not snapshot then
                    return ui.col({ w = "full", pad = 16, gap = 8, fill = "surface-1" }, {
                        ui.text("正在读取用量…", { size = 12, color = "text-weak" }),
                    })
                end

                local function card(label: string, meter: any?, key: string)
                    local value = pct(meter and meter.percent)
                    local resetsAt = meter and meter.resetsAt
                    local left: number? = nil
                    if type(resetsAt) == "number" then
                        local ok, now = pcall(function() return os.time() * 1000 end)
                        if ok then left = resetsAt - now end
                    end
                    return ui.col({
                        gap = 6,
                        pad = 12,
                        radius = 10,
                        fill = "surface-2",
                        border = "border-weak",
                    }, {
                        ui.text(label, { size = 11, color = "text-weak" }),
                        ui.metric({
                            value = value,
                            text = fmt(value),
                            weight = "semibold",
                            size = 22,
                            color = tone(value),
                        }),
                        ui.text("重置 · " .. duration(left), { size = 10, color = "text-weaker" }),
                        ui.text(trend(snapshot.history, key), { size = 10, color = "text-weaker" }),
                    })
                end

                local children = {
                    ui.text("OpenCode Go 用量", { size = 15, weight = "semibold" }),
                    ui.text("官方额度 · 每 10 秒刷新", { size = 11, color = "text-weak" }),
                    card("5 小时窗口", snapshot.rolling, "rolling"),
                    card("本周", snapshot.weekly, "weekly"),
                    card("本月", snapshot.monthly, "monthly"),
                    ui.button({
                        text = "刷新",
                        size = "small",
                        onPress = view:Handler(function() refresh() end),
                    }),
                }

                if stats then
                    table.insert(children, ui.text("今日概览", { size = 13, weight = "semibold" }))
                    table.insert(children, ui.row({ gap = 16, wrap = true }, {
                        ui.text("Steps " .. tostring(stats.steps or 0), { size = 11, color = "text-base" }),
                        ui.text("Prompts " .. tostring(stats.prompts or 0), { size = 11, color = "text-base" }),
                        ui.text("会话 " .. tostring(stats.sessions or 0), { size = 11, color = "text-base" }),
                        ui.text("Tokens " .. compact(tokens(stats.tokens)), { size = 11, color = "text-base" }),
                    }))
                    if type(stats.models) == "table" and #stats.models > 0 then
                        table.insert(children, ui.text("按模型用量 · 本机统计", { size = 13, weight = "semibold" }))
                        local count = math.min(8, #stats.models)
                        for i = 1, count do
                            local item = stats.models[i]
                            local model = type(item.model) == "table" and item.model or {}
                            table.insert(children, ui.row({ gap = 10, justify = "between" }, {
                                ui.text(tostring(model.id or "unknown"), { size = 11, truncate = true }),
                                ui.text(tostring(item.steps or 0) .. " 请求", { size = 11, color = "text-weak" }),
                            }))
                        end
                    end
                end

                return ui.col({
                    w = "full",
                    pad = 16,
                    gap = 12,
                    fill = "surface-1",
                    scrollY = true,
                }, children)
            end)
        end,
    })
end)
