/**
 * /embed/refund/:refundId
 *
 * The refund slip (components/refunds/RefundSlip) in a bare shell, for the
 * phone's print pipeline -- the same contract as /embed/receipt/:saleId:
 * the WebView carries the session, waits for window.__embedReady, and may
 * call window.__renderToPng() for a PNG of #pos-receipt-sheet.
 */
import React, { useEffect, useState } from 'react';
import html2canvas from 'html2canvas-pro';
import { useParams } from 'react-router-dom';
import RefundSlip from '../../components/refunds/RefundSlip';
import { supabase } from '../../lib/supabase';

const RefundEmbed = () => {
  const { refundId } = useParams();
  const [state, setState] = useState({ loading: true, refund: null, client: null, business: null, error: null });

  useEffect(() => {
    let cancelled = false;
    (async () => {
      try {
        const { data: refund, error } = await supabase.from('client_refunds').select('*').eq('id', refundId).maybeSingle();
        if (error) throw error;
        if (!refund) throw new Error('Refund not found');
        const [bizRes, cliRes] = await Promise.all([
          supabase.from('business_profile').select('*').eq('tenant_id', refund.tenant_id).maybeSingle(),
          refund.client_id
            ? supabase.from('clients').select('id, name').eq('id', refund.client_id).maybeSingle()
            : Promise.resolve({ data: null }),
        ]);
        if (!cancelled) setState({ loading: false, refund, client: cliRes?.data || null, business: bizRes?.data || null, error: null });
      } catch (e) {
        if (!cancelled) setState({ loading: false, refund: null, client: null, business: null, error: String(e.message || e) });
      }
    })();
    return () => { cancelled = true; };
  }, [refundId]);

  if (state.loading) return <div style={{ padding: 24, fontFamily: 'monospace' }}>Loading slip…</div>;
  if (state.error) return <div style={{ padding: 24, fontFamily: 'monospace', color: '#c00' }}>Error: {state.error}</div>;

  if (typeof window !== 'undefined') {
    window.__embedReady = true;
    window.__renderToPng = async (opts = {}) => {
      const scale = opts.scale || (window.devicePixelRatio || 2);
      const target = document.getElementById('pos-receipt-sheet') || document.body;
      const rect = target.getBoundingClientRect();
      const canvas = await html2canvas(target, {
        scale, useCORS: true, backgroundColor: '#ffffff', logging: false,
        windowWidth: rect.width, windowHeight: rect.height, x: 0, y: 0, width: rect.width, height: rect.height,
      });
      return JSON.stringify({ dataUrl: canvas.toDataURL('image/png'), cssW: rect.width, cssH: rect.height, scale });
    };
  }

  return (
    <div data-embed-ready="true" style={{ background: '#fff', width: 'fit-content', padding: 0 }}>
      <RefundSlip bare refund={{ ...state.refund, amount: Number(state.refund.amount) || 0 }}
        clientName={state.client?.name || ''} business={state.business || {}} onClose={() => {}} />
    </div>
  );
};

export default RefundEmbed;
