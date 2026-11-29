// Every call to the two services goes through request(), which turns any failure into an
// ApiError with a sentence a user can read. Views never see a raw fetch error.
const config = window.APP_CONFIG || {};

export const SERVICES = {
  kpi: { name: "KPI service", base: (config.KPI_URL || "http://localhost:8001").replace(/\/$/, "") },
  routing: { name: "routing service", base: (config.ROUTING_URL || "http://localhost:8002").replace(/\/$/, "") },
};

// On Azure the first request after idle starts a container (scaled to zero) and may find
// its database paused, which takes up to about a minute to resume. Meanwhile Azure answers
// 503 "App port is not ready" after about 30 seconds, without CORS headers, so the browser
// usually reports it as a network error. Both are retried, with a "starting up" notice, for
// up to 90 seconds; only then does the page show an error.
const WAKE_BUDGET_MS = 90000;
const ATTEMPT_TIMEOUT_MS = 45000;
const RETRY_DELAYS_MS = [2000, 4000, 8000, 10000];
const STARTING_STATUSES = new Set([502, 503, 504]);

export class ApiError extends Error {
  // kind: "unavailable" (down, unreachable, timed out), "not_found", "rejected" (4xx), "server" (5xx)
  constructor(service, status, kind, message) {
    super(message);
    this.service = service;
    this.status = status;
    this.kind = kind;
  }
}

async function send(svc, path, method, body, timeoutMs) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetch(svc.base + path, {
      method,
      headers: body === undefined ? {} : { "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: controller.signal,
      cache: "no-store",
    });
  } finally {
    clearTimeout(timer);
  }
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// Sends the request, and while the service looks like it is starting (503/502/504, a network
// error, or no answer in time) tries again with backoff until WAKE_BUDGET_MS is used up.
async function sendWhileStarting(service, path, method, body) {
  const svc = SERVICES[service];
  const deadline = Date.now() + WAKE_BUDGET_MS;
  let tries = 0;
  let waking = false;
  try {
    for (;;) {
      let failure;
      try {
        const left = deadline - Date.now();
        const response = await send(svc, path, method, body, Math.max(1000, Math.min(ATTEMPT_TIMEOUT_MS, left)));
        if (!STARTING_STATUSES.has(response.status)) return response;
        failure = "starting";
      } catch (err) {
        failure = err.name === "AbortError" ? "timeout" : "network";
      }
      // A POST or PUT that got no answer may still have been saved: sending it again could
      // save it twice. A network error or a 503 from Azure means it never reached the app.
      const unsafe = failure === "timeout" && method !== "GET";
      const wait = RETRY_DELAYS_MS[Math.min(tries, RETRY_DELAYS_MS.length - 1)];
      if (unsafe || Date.now() + wait >= deadline) {
        announce(service, false);
        throw new ApiError(service, 0, "unavailable", unavailableMessage(svc, failure, tries));
      }
      tries += 1;
      if (!waking) {
        waking = true;
        signalWaking(service, true);
      }
      await sleep(wait);
    }
  } finally {
    if (waking) signalWaking(service, false);
  }
}

function unavailableMessage(svc, failure, tries) {
  const waited = tries > 0 ? " It did not start within a minute and a half." : "";
  if (failure === "timeout") return `The ${svc.name} did not answer in time.${waited}`;
  if (failure === "starting") return `The ${svc.name} is unavailable right now.${waited}`;
  return `Could not reach the ${svc.name}: it is down, or your connection is.${waited}`;
}

async function request(service, path, { method = "GET", body } = {}) {
  const svc = SERVICES[service];
  const response = await sendWhileStarting(service, path, method, body);

  let data = null;
  try {
    const text = await response.text();
    data = text ? JSON.parse(text) : null;
  } catch {
    data = null;
  }
  const serverMessage = data && typeof data.error === "string" ? data.error : null;

  announce(service, true);
  if (response.status === 404) {
    throw new ApiError(service, 404, "not_found", capitalise(serverMessage || "Not found."));
  }
  if (response.status >= 400 && response.status < 500) {
    throw new ApiError(service, response.status, "rejected", capitalise(serverMessage || `The request was rejected (HTTP ${response.status}).`));
  }
  if (!response.ok) {
    throw new ApiError(service, response.status, "server", `The ${svc.name} hit an internal error (HTTP ${response.status}).`);
  }
  if (data === null) {
    throw new ApiError(service, response.status, "server", `The ${svc.name} sent an answer that could not be read.`);
  }
  return data;
}

function capitalise(text) {
  const trimmed = text.trim();
  const sentence = trimmed.charAt(0).toUpperCase() + trimmed.slice(1);
  return /[.!?]$/.test(sentence) ? sentence : sentence + ".";
}

// Lets the sidebar status react immediately when a call shows a service went up or down.
function announce(service, up) {
  window.dispatchEvent(new CustomEvent("service-seen", { detail: { service, up } }));
}

// Counts the calls currently waiting for a service to start; app.js shows the notice while
// any are waiting.
const wakingCalls = { kpi: 0, routing: 0 };
function signalWaking(service, started) {
  wakingCalls[service] = Math.max(0, wakingCalls[service] + (started ? 1 : -1));
  window.dispatchEvent(new CustomEvent("service-waking", { detail: { service, waking: wakingCalls[service] > 0 } }));
}

export function isWaking(service) {
  return wakingCalls[service] > 0;
}

// Runs promises side by side and never throws: each result is {ok, value} or {ok: false, error}.
export function settle(promises) {
  return Promise.all(promises.map((p) => p.then(
    (value) => ({ ok: true, value }),
    (error) => ({ ok: false, error: toApiError(error) }),
  )));
}

export function toApiError(error) {
  if (error instanceof ApiError) return error;
  return new ApiError(null, 0, "server", "Something unexpected went wrong in the page.");
}

const q = encodeURIComponent;

export const api = {
  // KPI service
  dashboard: (quarter) => request("kpi", `/dashboard?quarter=${q(quarter)}`),
  roles: () => request("kpi", "/roles").then((d) => d.roles),
  addRole: (name) => request("kpi", "/roles", { method: "POST", body: { name } }),
  members: () => request("kpi", "/members").then((d) => d.members),
  member: (id) => request("kpi", `/members/${q(id)}`),
  addMember: (member) => request("kpi", "/members", { method: "POST", body: member }),
  deactivate: (id) => request("kpi", `/members/${q(id)}/deactivate`, { method: "POST", body: {} }),
  memberKpis: (id) => request("kpi", `/members/${q(id)}/kpis`).then((d) => d.kpis),
  addKpi: (id, kpi) => request("kpi", `/members/${q(id)}/kpis`, { method: "POST", body: kpi }),
  targets: (id) => request("kpi", `/members/${q(id)}/targets`).then((d) => d.targets),
  setTarget: (id, target) => request("kpi", `/members/${q(id)}/targets`, { method: "PUT", body: target }),

  // Routing service
  leads: () => request("routing", "/leads").then((d) => d.leads),
  lead: (id) => request("routing", `/leads/${q(id)}`),
  addLead: (lead) => request("routing", "/leads", { method: "POST", body: lead }),
  addOutcome: (id, stage) => request("routing", `/leads/${q(id)}/outcomes`, { method: "POST", body: { stage } }),
  leaderboard: () => request("routing", "/leaderboard"),
};

// Health is read directly so a 503 body ({db: "unavailable"}) can be told apart from "unreachable".
export async function health(service) {
  const svc = SERVICES[service];
  const controller = new AbortController();
  // long enough for Azure's own 503 on a cold start (about 30 s), so a service that is only
  // waking up is not reported as unreachable too early
  const timer = setTimeout(() => controller.abort(), 60000);
  try {
    const response = await fetch(svc.base + "/health", { cache: "no-store", signal: controller.signal });
    const data = await response.json().catch(() => ({}));
    if (response.ok) return { state: "up", text: "Running" };
    if (data && data.db === "unavailable") return { state: "degraded", text: "Database down" };
    return { state: "down", text: "Unavailable" };
  } catch {
    return { state: "down", text: "Unreachable" };
  } finally {
    clearTimeout(timer);
  }
}
