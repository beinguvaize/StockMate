// IRN worker — claims queued IRN jobs, calls NIC IRP, reports back.
// Stub mode by default (simulates success). Real mode active when all four
// NIC_* env vars are set. Designed to be invoked on a cron schedule.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY  = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const NIC_USERNAME      = Deno.env.get("NIC_USERNAME");
const NIC_PASSWORD      = Deno.env.get("NIC_PASSWORD");
const NIC_CLIENT_ID     = Deno.env.get("NIC_CLIENT_ID");
const NIC_CLIENT_SECRET = Deno.env.get("NIC_CLIENT_SECRET");
const NIC_BASE_URL      = Deno.env.get("NIC_BASE_URL") ?? "https://einvapi.charteredinfo.com";
const LIVE_MODE = !!(NIC_USERNAME && NIC_PASSWORD && NIC_CLIENT_ID && NIC_CLIENT_SECRET);

const supabase = createClient(SUPABASE_URL, SERVICE_KEY, {
  auth: { autoRefreshToken: false, persistSession: false },
});

interface IrnJob {
  id: string;
  invoice_id: string;
  tenant_id: string;
  attempts: number;
  request_payload: Record<string, unknown> | null;
}

interface NicSuccess {
  irn: string;
  ack_no: string;
  ack_date: string;
  signed_qr: string;
  signed_invoice: string;
  raw: unknown;
}

interface NicFailure {
  error_code: string;
  error_message: string;
  raw: unknown;
}

type NicResult = { ok: true; value: NicSuccess } | { ok: false; value: NicFailure };

async function callNicIrp(job: IrnJob): Promise<NicResult> {
  if (!LIVE_MODE) {
    const total = Number((job.request_payload as Record<string, unknown> | null)?.grand_total ?? 0);
    if (total <= 0) {
      return {
        ok: false,
        value: {
          error_code: "SIM_NO_TOTAL",
          error_message: "Stub: invoice has no grand total",
          raw: { simulated: true },
        },
      };
    }
    const fake = `01AAACA1234A1Z5${job.invoice_id.replace(/[^A-Z0-9]/gi, "").slice(-12).toUpperCase().padEnd(12, "0")}`;
    return {
      ok: true,
      value: {
        irn: fake,
        ack_no: String(112000000000 + Math.floor(Math.random() * 999999)),
        ack_date: new Date().toISOString(),
        signed_qr: `eyJzaW11bGF0ZWQiOnRydWUsImludm9pY2VfaWQiOiIke2pvYi5pbnZvaWNlX2lkfSJ9`,
        signed_invoice: "",
        raw: { simulated: true, job_id: job.id },
      },
    };
  }

  return {
    ok: false,
    value: {
      error_code: "NOT_IMPLEMENTED",
      error_message: "Live NIC IRP call not yet wired — set LIVE_MODE flag once auth/payload schema implemented",
      raw: { live_mode: true, base_url: NIC_BASE_URL },
    },
  };
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST" && req.method !== "GET") {
    return new Response("Method not allowed", { status: 405 });
  }

  const { data: stalled } = await supabase.rpc("requeue_stalled_irn_jobs");

  const { data: jobs, error: claimErr } = await supabase.rpc("claim_next_irn_jobs", {
    p_limit: 10,
    p_lease_seconds: 120,
  });
  if (claimErr) {
    return new Response(JSON.stringify({ error: claimErr.message }), {
      status: 500,
      headers: { "Content-Type": "application/json" },
    });
  }

  const results: Array<{ job_id: string; status: string; error?: string }> = [];

  for (const job of (jobs ?? []) as IrnJob[]) {
    try {
      const r = await callNicIrp(job);
      if (r.ok) {
        const { error } = await supabase.rpc("complete_irn_job", {
          p_job_id: job.id,
          p_success: true,
          p_irn: r.value.irn,
          p_ack_no: r.value.ack_no,
          p_ack_date: r.value.ack_date,
          p_signed_qr: r.value.signed_qr,
          p_signed_invoice: r.value.signed_invoice,
          p_response_payload: r.value.raw,
        });
        results.push({ job_id: job.id, status: error ? "complete_error" : "success", error: error?.message });
      } else {
        const { error } = await supabase.rpc("complete_irn_job", {
          p_job_id: job.id,
          p_success: false,
          p_error_code: r.value.error_code,
          p_error_message: r.value.error_message,
          p_response_payload: r.value.raw,
        });
        results.push({ job_id: job.id, status: error ? "complete_error" : "failed", error: error?.message ?? r.value.error_message });
      }
    } catch (e) {
      await supabase.rpc("complete_irn_job", {
        p_job_id: job.id,
        p_success: false,
        p_error_code: "WORKER_EXCEPTION",
        p_error_message: e instanceof Error ? e.message : String(e),
      });
      results.push({ job_id: job.id, status: "exception", error: e instanceof Error ? e.message : String(e) });
    }
  }

  return new Response(
    JSON.stringify({
      claimed: (jobs ?? []).length,
      stalled_requeued: stalled ?? 0,
      live_mode: LIVE_MODE,
      results,
    }),
    { headers: { "Content-Type": "application/json" } }
  );
});
