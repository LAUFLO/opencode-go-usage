// opencode-go-usage server entry
import { Plugin } from "@opencode/plugin"
import {
  GoUsage,
  type GoModel,
  type GoModels,
  type ConsoleUsage,
  type LedgerDay,
  type Meter,
  type PeakPrice,
  type PriceTier,
  type Sample,
  type UsageSnapshot,
} from "./src/rpc.ts"
import { createLedger } from "./src/server/ledger.ts"

const USAGE_ENDPOINT = "https://opencode.ai/zen/go/v1/usage"
const MODELS_ENDPOINT = "https://opencode.ai/zen/go/v1/models"
const CONSOLE_MODELS_ENDPOINT = "https://opencode.ai/inference/v1/models"
const CONSOLE_USAGE_ENDPOINT = "https://opencode.ai/console/api/v2/usage/export?range=30d"
const CONSOLE_USAGE_TTL = 5 * 60_000
const USAGE_TTL = 15_000
const MODELS_TTL = 10 * 60_000
const SAMPLE_INTERVAL = 60_000
const HISTORY_WINDOW = 24 * 60 * 60_000
const HISTORY_KEY = "usage-history"

type RawMeter = {
  status?: string
  percent?: number
  resetsAt?: string
}

type RawUsageBody = {
  usage?: {
    rolling?: RawMeter
    weekly?: RawMeter
    monthly?: RawMeter
  }
}

type RawPriceOverride = {
  when?: { context?: { gt?: number } }
  price?: number
  cache?: { read?: number; write?: number }
}

type RawMultiplier = {
  when?: {
    utc_days?: string[] | { in?: string[] }
    any?: { all?: { utc_hours?: { gte?: string; lt?: string } }[] }[]
  }
  factor?: number
}

type RawModelCost = {
  text?: {
    input?: {
      price?: number
      cache?: { read?: number; write?: number }
      overrides?: RawPriceOverride[]
    }
    output?: {
      price?: number
      overrides?: RawPriceOverride[]
    }
    cache?: { read?: number; write?: number }
  }
  multipliers?: RawMultiplier[]
}

type RawModel = {
  id?: string
  name?: string
  cost?: RawModelCost
  limit?: { context?: number; output?: number }
}

type RawModelsBody = {
  data?: RawModel[]
}

function toMeter(raw: RawMeter | undefined): Meter | undefined {
  if (!raw) return undefined
  if (typeof raw.percent !== "number" || !Number.isFinite(raw.percent)) return undefined
  const resetsAt = typeof raw.resetsAt === "string" ? Date.parse(raw.resetsAt) : Number.NaN
  if (!Number.isFinite(resetsAt)) return undefined

  return {
    percent: Math.max(0, Math.min(100, raw.percent)),
    limited: raw.status === "rate-limited",
    resetsAt,
  }
}

function price(value: unknown) {
  return typeof value === "number" && Number.isFinite(value) ? value : 0
}

function toTiers(text: RawModelCost["text"]): PriceTier[] {
  if (!text) return []
  const inputOverrides = text.input?.overrides ?? []
  const outputOverrides = text.output?.overrides ?? []
  const thresholds = new Set<number>()
  for (const item of [...inputOverrides, ...outputOverrides]) {
    const gt = item.when?.context?.gt
    if (typeof gt === "number" && Number.isFinite(gt)) thresholds.add(gt)
  }

  const tiers: PriceTier[] = []
  for (const gt of thresholds) {
    const input = inputOverrides.find((item) => item.when?.context?.gt === gt)
    const output = outputOverrides.find((item) => item.when?.context?.gt === gt)
    tiers.push({
      contextGt: gt,
      input: price(input?.price ?? text.input?.price),
      output: price(output?.price ?? text.output?.price),
      cacheRead: price(input?.cache?.read ?? text.input?.cache?.read ?? text.cache?.read),
      cacheWrite: price(input?.cache?.write ?? text.input?.cache?.write ?? text.cache?.write),
    })
  }
  return tiers.sort((a, b) => a.contextGt - b.contextGt)
}

const DAY_INDEX: Record<string, number> = {
  sun: 0,
  mon: 1,
  tue: 2,
  wed: 3,
  thu: 4,
  fri: 5,
  sat: 6,
}

function toPeak(multipliers: RawMultiplier[] | undefined): PeakPrice | undefined {
  for (const item of multipliers ?? []) {
    const factor = typeof item.factor === "number" && item.factor > 1 ? item.factor : undefined
    if (!factor) continue

    const windows: { start: string; end: string }[] = []
    for (const group of item.when?.any ?? []) {
      const gte = group.all?.find((condition) => condition.utc_hours?.gte)?.utc_hours?.gte
      const lt = group.all?.find((condition) => condition.utc_hours?.lt)?.utc_hours?.lt
      if (gte && lt) windows.push({ start: gte, end: lt })
    }
    if (windows.length === 0) continue

    const rawDays = item.when?.utc_days
    const dayList = Array.isArray(rawDays) ? rawDays : Array.isArray(rawDays?.in) ? rawDays.in : []
    const days = dayList
      .map((day) => DAY_INDEX[String(day).toLowerCase()])
      .filter((day): day is number => typeof day === "number")

    return { factor, windows, utcDays: days.length > 0 ? days : undefined }
  }
  return undefined
}

function toModel(raw: RawModel): GoModel | undefined {
  if (typeof raw.id !== "string" || !raw.id) return undefined

  const text = raw.cost?.text
  const input = price(text?.input?.price)
  const output = price(text?.output?.price)
  const model: GoModel = {
    id: raw.id,
    name: typeof raw.name === "string" && raw.name ? raw.name : raw.id,
    input,
    output,
    cacheRead: price(text?.input?.cache?.read ?? text?.cache?.read),
    cacheWrite: price(text?.input?.cache?.write ?? text?.cache?.write),
    context: price(raw.limit?.context),
    outputLimit: price(raw.limit?.output),
    tiers: toTiers(text),
    free: input === 0 && output === 0,
  }

  const peak = toPeak(raw.cost?.multipliers)
  if (peak) model.peak = peak
  return model
}

function isSample(value: unknown): value is Sample {
  if (!value || typeof value !== "object") return false
  const sample = value as Record<string, unknown>
  return (
    typeof sample.at === "number" &&
    typeof sample.rolling === "number" &&
    typeof sample.weekly === "number" &&
    typeof sample.monthly === "number"
  )
}

export default Plugin.define({
  id: "opencode-go-usage",
  async setup(ctx) {
    let history: Sample[] = []
    try {
      const stored = await ctx.storage.get(HISTORY_KEY)
      if (Array.isArray(stored)) {
        const cutoff = Date.now() - HISTORY_WINDOW
        history = stored.filter(isSample).filter((sample) => sample.at >= cutoff)
      }
    } catch {
      history = []
    }

    const getCredential = async (): Promise<{ key: string } | { error: string }> => {
      try {
        // Go 现在共用 Console (opencode) 的 OAuth 连接；opencode-go 仅作旧版回退
        const connection =
          (await ctx.integration.connection.active("opencode")) ??
          (await ctx.integration.connection.active("opencode-go"))
        if (!connection) return { error: "尚未连接 OpenCode Console，请先运行 /connect 登录 OpenCode 账号。" }
        const credential = await ctx.integration.connection.resolve(connection)
        if (!credential) return { error: "OpenCode Console 凭据不可用。" }
        // Console 登录返回 OAuth 凭据，其 access token 可直接作为 Bearer key
        const key =
          credential.type === "key"
            ? credential.key
            : (credential as { access?: unknown }).access
        if (typeof key !== "string" || !key) return { error: `无法从 ${credential.type} 凭据中取得 API key。` }
        return { key }
      } catch (error) {
        return { error: `读取 OpenCode Go 凭据失败：${String(error)}` }
      }
    }

    const appendSample = (rolling: Meter, weekly: Meter, monthly: Meter) => {
      const now = Date.now()
      if (history.length > 0 && now - history[history.length - 1].at < SAMPLE_INTERVAL) return
      history = history.filter((sample) => sample.at >= now - HISTORY_WINDOW)
      history.push({
        at: now,
        rolling: rolling.percent,
        weekly: weekly.percent,
        monthly: monthly.percent,
      })
      void ctx.storage.set(HISTORY_KEY, history).catch((error) => {
        console.error("[opencode-go-usage] failed to save history", error)
      })
    }

    let usageCache: { at: number; value: UsageSnapshot } | undefined
    let usageInflight: Promise<UsageSnapshot> | undefined

    const readUsage = async (refresh: boolean): Promise<UsageSnapshot> => {
      if (!refresh && usageCache && Date.now() - usageCache.at < USAGE_TTL) {
        return { ...usageCache.value, history }
      }
      if (usageInflight) return usageInflight

      usageInflight = (async () => {
        const credential = await getCredential()
        if ("error" in credential) {
          return { connected: false, error: credential.error, history }
        }

        const started = Date.now()
        let response: Awaited<ReturnType<typeof fetch>>
        try {
          response = await fetch(USAGE_ENDPOINT, {
            headers: {
              Authorization: `Bearer ${credential.key}`,
              Accept: "application/json",
            },
          })
        } catch (error) {
          return { connected: true, error: `请求 OpenCode Go 用量失败：${String(error)}`, history }
        }
        const latencyMs = Date.now() - started

        if (!response.ok) {
          const detail = await response.text().catch(() => "")
          return {
            connected: true,
            error: `OpenCode Go 用量接口返回 HTTP ${response.status}${detail ? `：${detail.slice(0, 200)}` : ""}`,
            latencyMs,
            history,
          }
        }

        let body: RawUsageBody
        try {
          body = (await response.json()) as RawUsageBody
        } catch (error) {
          return { connected: true, error: `解析用量数据失败：${String(error)}`, latencyMs, history }
        }

        const rolling = toMeter(body.usage?.rolling)
        const weekly = toMeter(body.usage?.weekly)
        const monthly = toMeter(body.usage?.monthly)

        if (!rolling || !weekly || !monthly) {
          return { connected: true, error: "用量接口返回的数据格式不符合预期。", latencyMs, history }
        }

        appendSample(rolling, weekly, monthly)
        const value: UsageSnapshot = {
          connected: true,
          fetchedAt: Date.now(),
          latencyMs,
          rolling,
          weekly,
          monthly,
          history,
        }
        usageCache = { at: Date.now(), value }
        return value
      })().finally(() => {
        usageInflight = undefined
      })

      return usageInflight
    }

    let modelsCache: { at: number; value: GoModels } | undefined
    let modelsInflight: Promise<GoModels> | undefined

    const readModels = async (refresh: boolean): Promise<GoModels> => {
      if (!refresh && modelsCache && Date.now() - modelsCache.at < MODELS_TTL) return modelsCache.value
      if (modelsInflight) return modelsInflight

      modelsInflight = (async () => {
        const credential = await getCredential()
        if ("error" in credential) {
          return { fetchedAt: Date.now(), models: [], error: credential.error }
        }

        const headers = {
          Authorization: `Bearer ${credential.key}`,
          Accept: "application/json",
        }

        const [goResult, consoleResult] = await Promise.allSettled([
          fetch(MODELS_ENDPOINT, { headers }),
          fetch(CONSOLE_MODELS_ENDPOINT, { headers }),
        ])

        if (goResult.status === "rejected") {
          return {
            fetchedAt: Date.now(),
            models: [],
            error: `请求模型列表失败：${String(goResult.reason)}`,
          }
        }

        const goResponse = goResult.value
        if (!goResponse.ok) {
          return {
            fetchedAt: Date.now(),
            models: [],
            error: `模型列表接口返回 HTTP ${goResponse.status}`,
          }
        }

        let goBody: RawModelsBody
        try {
          goBody = (await goResponse.json()) as RawModelsBody
        } catch (error) {
          return { fetchedAt: Date.now(), models: [], error: `解析模型列表失败：${String(error)}` }
        }

        let consoleBody: RawModelsBody | undefined
        if (consoleResult.status === "fulfilled" && consoleResult.value.ok) {
          try {
            consoleBody = (await consoleResult.value.json()) as RawModelsBody
          } catch {
            consoleBody = undefined
          }
        }

        const byId = new Map<string, GoModel>()
        for (const raw of [...(consoleBody?.data ?? []), ...(goBody.data ?? [])]) {
          const model = toModel(raw)
          if (model) byId.set(model.id, model)
        }
        const models = [...byId.values()]
        const value = { fetchedAt: Date.now(), models }
        modelsCache = { at: Date.now(), value }
        return value
      })().finally(() => {
        modelsInflight = undefined
      })

      return modelsInflight
    }

    const ledger = createLedger(ctx.storage)
    await ledger.load()

    try {
      const sessions = await ctx.session.list({ limit: 500 })
      const list = Array.isArray(sessions) ? sessions : (sessions as { data?: unknown })?.data
      if (Array.isArray(list)) {
        ledger.seed(
          list as { id?: string; model?: { id: string; providerID: string; variant?: string } }[],
        )
      }
    } catch {
      // seeding only improves model attribution; ignore failures
    }

    const controller = new AbortController()
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({
          types: ["session.created", "session.step.ended", "session.model.selected", "session.usage.recorded"],
          signal: controller.signal,
        })) {
          ledger.handle(event)
        }
      } catch {
        // stream closed or aborted
      }
    })()

    const parseCsv = (text: string): string[][] => {
      const rows: string[][] = []
      let row: string[] = []
      let field = ""
      let quoted = false
      for (let i = 0; i < text.length; i += 1) {
        const ch = text[i]
        if (quoted) {
          if (ch === '"' && text[i + 1] === '"') {
            field += '"'
            i += 1
          } else if (ch === '"') {
            quoted = false
          } else {
            field += ch
          }
        } else if (ch === '"') {
          quoted = true
        } else if (ch === ',') {
          row.push(field)
          field = ""
        } else if (ch === '\n') {
          row.push(field)
          rows.push(row)
          row = []
          field = ""
        } else if (ch !== '\r') {
          field += ch
        }
      }
      if (field || row.length > 0) {
        row.push(field)
        rows.push(row)
      }
      return rows
    }

    let consoleUsageCache: { at: number; value: ConsoleUsage } | undefined
    let consoleUsageInflight: Promise<ConsoleUsage> | undefined

    const readConsoleUsage = async (refresh: boolean): Promise<ConsoleUsage> => {
      if (!refresh && consoleUsageCache && Date.now() - consoleUsageCache.at < CONSOLE_USAGE_TTL) {
        return consoleUsageCache.value
      }
      if (consoleUsageInflight) return consoleUsageInflight

      consoleUsageInflight = (async () => {
        const empty: ConsoleUsage = {
          ok: false,
          status: 0,
          days: [],
          models: [],
          total: { requests: 0, tokens: 0, cost: 0 },
        }
        const credential = await getCredential()
        if ("error" in credential) return { ...empty, error: credential.error }

        try {
          const response = await fetch(CONSOLE_USAGE_ENDPOINT, {
            headers: {
              Authorization: `Bearer ${credential.key}`,
              Accept: "text/csv",
            },
          })
          if (!response.ok) {
            return { ...empty, status: response.status, error: `Usage export 返回 HTTP ${response.status}` }
          }

          const rows = parseCsv(await response.text())
          const header = rows[0] ?? []
          const column = (name: string) => header.indexOf(name)
          const iDay = column("day")
          const iRequests = column("requests")
          const iInput = column("input_tokens")
          const iOutput = column("output_tokens")
          const iCacheRead = column("cache_read_tokens")
          const iCache5m = column("cache_write_5m_tokens")
          const iCache1h = column("cache_write_1h_tokens")
          const iCost = column("cost_usd")
          const iProvider = column("provider")
          const iModel = column("model")

          const dayMap = new Map<string, { requests: number; tokens: number; cost: number }>()
          const modelMap = new Map<string, ConsoleUsage["models"][number]>()
          const total = { requests: 0, tokens: 0, cost: 0 }

          for (const row of rows.slice(1)) {
            const day = iDay >= 0 ? String(row[iDay] ?? "") : ""
            if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) continue

            const requests = iRequests >= 0 ? Number(row[iRequests]) || 0 : 0
            const tokens =
              (iInput >= 0 ? Number(row[iInput]) || 0 : 0) +
              (iOutput >= 0 ? Number(row[iOutput]) || 0 : 0) +
              (iCacheRead >= 0 ? Number(row[iCacheRead]) || 0 : 0) +
              (iCache5m >= 0 ? Number(row[iCache5m]) || 0 : 0) +
              (iCache1h >= 0 ? Number(row[iCache1h]) || 0 : 0)
            const cost = iCost >= 0 ? Number(row[iCost]) || 0 : 0
            const provider = iProvider >= 0 ? String(row[iProvider] ?? "") : ""
            const model = iModel >= 0 ? String(row[iModel] ?? "") : ""

            const dayValue = dayMap.get(day) ?? { requests: 0, tokens: 0, cost: 0 }
            dayValue.requests += requests
            dayValue.tokens += tokens
            dayValue.cost += cost
            dayMap.set(day, dayValue)

            const modelKey = `${provider}/${model}`
            const modelValue = modelMap.get(modelKey) ?? {
              provider,
              model,
              requests: 0,
              tokens: 0,
              cost: 0,
            }
            modelValue.requests += requests
            modelValue.tokens += tokens
            modelValue.cost += cost
            modelMap.set(modelKey, modelValue)

            total.requests += requests
            total.tokens += tokens
            total.cost += cost
          }

          const value: ConsoleUsage = {
            ok: true,
            status: response.status,
            days: [...dayMap.entries()]
              .sort((a, b) => a[0].localeCompare(b[0]))
              .map(([date, item]) => ({ date, ...item })),
            models: [...modelMap.values()].sort((a, b) => b.cost - a.cost),
            total,
          }
          consoleUsageCache = { at: Date.now(), value }
          return value
        } catch (error) {
          return { ...empty, error: String(error) }
        }
      })().finally(() => {
        consoleUsageInflight = undefined
      })

      return consoleUsageInflight
    }

    await ctx.rpc.register(GoUsage, {
      get: async (input) => readUsage((input as { refresh?: boolean } | undefined)?.refresh === true),
      models: async (input) => readModels((input as { refresh?: boolean } | undefined)?.refresh === true),
      ledger: async (input) => {
        const value = input as { directory?: string } | undefined
        return { days: ledger.snapshot(value?.directory) }
      },
      backfill: async (input) => {
        const value = input as { directory: string; days: LedgerDay[] }
        return { added: ledger.backfill(value.directory, value.days) }
      },
      consoleUsage: async (input) =>
        readConsoleUsage((input as { refresh?: boolean } | undefined)?.refresh === true),
    })

    return async () => {
      controller.abort()
      await ledger.flush()
    }
  },
})
