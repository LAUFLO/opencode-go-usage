--!strict
local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

local REFRESH_SECONDS = 10
local RPC_PATH = "/api/rpc/opencode-go-usage/get"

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

return plugin.defineWindow(function(ctx)
    local Server = ctx:GetService("Server")
    local Layout = ctx:GetService("Layout")
    local changed = ctx:CreateSignal()

    local snapshot: any? = nil
    local errorText: string? = nil
    local fetching = false

    local function refresh()
        if fetching then return end
        fetching = true
        task.spawn(function()
            local res = Server:RequestAsync("POST", RPC_PATH, { input = {} })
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

    ctx:AddComposerPill({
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
        description = "OpenCode Go quota",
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

                local function card(label: string, meter: any?)
                    local value = pct(meter and meter.percent)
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
                    })
                end

                return ui.col({
                    w = "full",
                    pad = 16,
                    gap = 12,
                    fill = "surface-1",
                    scrollY = true,
                }, {
                    ui.text("OpenCode Go 用量", { size = 15, weight = "semibold" }),
                    ui.text("官方额度 · 每 10 秒刷新", { size = 11, color = "text-weak" }),
                    card("5 小时窗口", snapshot.rolling),
                    card("本周", snapshot.weekly),
                    card("本月", snapshot.monthly),
                    ui.button({
                        text = "刷新",
                        size = "small",
                        onPress = view:Handler(function() refresh() end),
                    }),
                })
            end)
        end,
    })
end)
