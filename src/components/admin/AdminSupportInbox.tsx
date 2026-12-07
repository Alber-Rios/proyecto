import React, { useEffect, useMemo, useState } from 'react';
import { Clock, Inbox, Mail, RefreshCw, Send } from 'lucide-react';
import { Sensitive } from '../Sensitive.tsx';
import {
  SupportTicket,
  TICKET_STATUS_LABEL,
  TicketStatus,
  adminUpdateSupportTicket,
  listSupportTickets,
  topicLabel,
} from '../../lib/supportApi.ts';

type Filter = 'open' | 'all';

const isOpen = (t: SupportTicket) => t.status === 'open' || t.status === 'in_progress';

/** Bandeja de mensajes del formulario de contacto (con o sin cuenta). */
export const AdminSupportInbox: React.FC<{ onCountChange?: (open: number) => void }> = ({ onCountChange }) => {
  const [tickets, setTickets] = useState<SupportTicket[]>([]);
  const [loading, setLoading] = useState(true);
  const [filter, setFilter] = useState<Filter>('open');
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [busyId, setBusyId] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const load = async () => {
    setLoading(true);
    const list = await listSupportTickets();
    setTickets(list);
    setLoading(false);
  };

  useEffect(() => {
    load();
  }, []);

  const openCount = tickets.filter(isOpen).length;
  useEffect(() => {
    onCountChange?.(openCount);
  }, [openCount, onCountChange]);

  const visible = useMemo(() => (filter === 'open' ? tickets.filter(isOpen) : tickets), [tickets, filter]);

  const update = async (t: SupportTicket, status: TicketStatus, withReply: boolean) => {
    const reply = (drafts[t.id] ?? '').trim();
    if (withReply && reply.length < 5) {
      setError('Escribe una respuesta antes de enviarla.');
      return;
    }
    setError(null);
    setBusyId(t.id);
    const err = await adminUpdateSupportTicket(t.id, withReply ? { status, adminReply: reply } : { status });
    setBusyId(null);
    if (err) {
      setError(err);
      return;
    }
    setTickets((prev) =>
      prev.map((x) => (x.id === t.id ? { ...x, status, ...(withReply ? { adminReply: reply, repliedAt: new Date().toISOString() } : {}) } : x))
    );
    if (withReply) setDrafts((d) => ({ ...d, [t.id]: '' }));
  };

  const mailto = (t: SupportTicket) =>
    `mailto:${t.contactEmail}?subject=${encodeURIComponent(`Re: ${t.subject} · Spotly`)}&body=${encodeURIComponent(
      `Hola ${t.contactName.split(' ')[0]}:\n\n${drafts[t.id] || ''}\n\nEquipo Spotly`
    )}`;

  return (
    <div className="space-y-5">
      <div className="flex flex-col justify-between gap-3 sm:flex-row sm:items-end">
        <div>
          <h2 className="text-xl font-bold text-slate-900">Mensajes de soporte</h2>
          <p className="text-sm text-slate-600">
            Lo que escriben las personas desde «Escríbenos», con o sin cuenta. Si la persona tiene cuenta, tu respuesta le llega como notificación; si no, respóndele por correo.
          </p>
        </div>
        <div className="flex gap-2">
          {(['open', 'all'] as const).map((f) => (
            <button
              key={f}
              type="button"
              onClick={() => setFilter(f)}
              aria-pressed={filter === f}
              className={`whitespace-nowrap rounded-xl border px-3.5 py-2 text-xs font-bold ${filter === f ? 'border-slate-900 bg-slate-900 text-white' : 'border-slate-200 bg-white text-slate-700 hover:bg-slate-50'}`}
            >
              {f === 'open' ? `Pendientes (${openCount})` : `Todos (${tickets.length})`}
            </button>
          ))}
          <button
            type="button"
            onClick={load}
            aria-label="Actualizar"
            className="rounded-xl border border-slate-200 bg-white px-3 py-2 text-slate-600 hover:bg-slate-50"
          >
            <RefreshCw className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
          </button>
        </div>
      </div>

      {error && <p role="alert" className="rounded-xl border border-rose-200 bg-rose-50 px-3 py-2 text-sm text-rose-700">{error}</p>}

      {!loading && visible.length === 0 && (
        <div className="rounded-3xl border border-slate-200 bg-white px-6 py-14 text-center">
          <Inbox className="mx-auto h-10 w-10 text-slate-300" />
          <p className="mt-3 text-sm font-semibold text-slate-700">{filter === 'open' ? 'No hay mensajes pendientes.' : 'Aún no llegan mensajes.'}</p>
        </div>
      )}

      <div className="space-y-4">
        {visible.map((t) => (
          <article key={t.id} className="space-y-3 rounded-3xl border border-slate-200 bg-white p-5 shadow-xs sm:p-6">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex flex-wrap items-center gap-2">
                <span className={`rounded-full px-2.5 py-0.5 text-xs font-bold ${t.topic.startsWith('privacy') ? 'bg-violet-100 text-violet-800' : 'bg-slate-100 text-slate-700'}`}>
                  {topicLabel(t.topic)}
                </span>
                <span className={`rounded-full px-2.5 py-0.5 text-xs font-bold ${isOpen(t) ? 'bg-amber-100 text-amber-900' : t.status === 'resolved' ? 'bg-emerald-100 text-emerald-800' : 'bg-slate-100 text-slate-600'}`}>
                  {TICKET_STATUS_LABEL[t.status]}
                </span>
                <span className="text-xs text-slate-500">{t.userId ? 'Con cuenta' : 'Sin cuenta'}</span>
              </div>
              <span className="flex items-center gap-1 text-xs text-slate-500">
                <Clock className="h-3 w-3" /> {new Date(t.createdAt).toLocaleString('es-CL', { dateStyle: 'short', timeStyle: 'short' })}
              </span>
            </div>
            <h3 className="text-base font-bold text-slate-900">{t.subject}</h3>
            <p className="text-sm text-slate-600">
              <strong className="text-slate-800">{t.contactName}</strong> · <Sensitive kind="email" value={t.contactEmail} />
            </p>
            <p className="whitespace-pre-line rounded-xl bg-slate-50 p-3.5 text-sm leading-relaxed text-slate-800">{t.message}</p>
            {t.topic.startsWith('privacy') && (
              <p className="text-xs text-violet-800">
                Solicitud de privacidad: confirma la identidad antes de entregar o borrar datos. Para eliminar una cuenta usa «Usuarios» → la persona → Eliminar.
              </p>
            )}
            {t.adminReply && (
              <p className="whitespace-pre-line rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-950">
                <strong>Tu respuesta:</strong> {t.adminReply}
              </p>
            )}
            {t.status !== 'closed' && (
              <div className="space-y-2">
                <label htmlFor={`reply-${t.id}`} className="block text-xs font-bold text-slate-700">Responder</label>
                <textarea
                  id={`reply-${t.id}`}
                  rows={3}
                  value={drafts[t.id] ?? ''}
                  onChange={(e) => setDrafts((d) => ({ ...d, [t.id]: e.target.value }))}
                  className="w-full resize-y rounded-xl border border-slate-300 px-3.5 py-2.5 text-sm focus:outline-hidden focus:ring-2 focus:ring-rose-500"
                  maxLength={4000}
                />
                <div className="flex flex-wrap gap-2">
                  <button
                    type="button"
                    disabled={busyId === t.id}
                    onClick={() => update(t, 'resolved', true)}
                    className="inline-flex items-center gap-1.5 rounded-xl bg-slate-900 px-4 py-2.5 text-xs font-bold text-white hover:bg-black disabled:opacity-60"
                  >
                    <Send className="h-3.5 w-3.5" /> Guardar respuesta
                  </button>
                  <a
                    href={mailto(t)}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-slate-300 bg-white px-4 py-2.5 text-xs font-bold text-slate-800 hover:bg-slate-50"
                  >
                    <Mail className="h-3.5 w-3.5" /> Responder por correo
                  </a>
                  {t.status === 'open' && (
                    <button type="button" disabled={busyId === t.id} onClick={() => update(t, 'in_progress', false)} className="rounded-xl border border-slate-200 px-4 py-2.5 text-xs font-bold text-slate-700 hover:bg-slate-50">
                      Marcar en revisión
                    </button>
                  )}
                  <button type="button" disabled={busyId === t.id} onClick={() => update(t, 'closed', false)} className="rounded-xl border border-slate-200 px-4 py-2.5 text-xs font-bold text-slate-700 hover:bg-slate-50">
                    Cerrar
                  </button>
                </div>
              </div>
            )}
          </article>
        ))}
      </div>
    </div>
  );
};
