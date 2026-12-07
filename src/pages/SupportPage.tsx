import React, { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { Sensitive } from '../components/Sensitive.tsx';
import { useApp } from '../context/AppContext.tsx';
import { formatClp } from '../utils/formatters.ts';
import {
  SUPPORT_TOPICS,
  SupportTicket,
  SupportTopic,
  TICKET_STATUS_LABEL,
  closeSupportTicket,
  listSupportTickets,
  submitSupportTicket,
  topicLabel,
} from '../lib/supportApi.ts';
import type { Reservation } from '../types.ts';
import {
  AlertCircle,
  ArrowRight,
  Building2,
  CheckCircle2,
  Clock,
  HelpCircle,
  Mail,
  MessageSquareWarning,
  Send,
  ShieldCheck,
} from 'lucide-react';

interface SupportPageProps {
  onNavigate: (view: string) => void;
  onOpenAuth?: (mode: 'login' | 'register', notice?: string) => void;
  /** Dentro de un panel: sin márgenes de página y el título como subtítulo. */
  embedded?: boolean;
}

const TENANT_CATEGORIES = [
  'El lugar no es como estaba publicado',
  'Falla de equipamiento, internet o servicios',
  'No pude entrar o el propietario no cumplió',
  'Limpieza, seguridad o infraestructura',
  'Devolución de garantía o cobros',
  'Otro problema',
];

const OWNER_CATEGORIES = [
  'Daños en el espacio',
  'No respetó las reglas del espacio',
  'Usó el espacio fuera del horario reservado',
  'Más personas que las permitidas',
  'Otro problema',
];

const FAQ: Array<{ q: string; a: React.ReactNode }> = [
  {
    q: '¿Cómo cancelo una reserva y cuánto me devuelven?',
    a: (
      <>
        Desde <strong>Mis reservas</strong>. Con 24 horas o más de anticipación te devolvemos todo; con menos, todo menos la comisión de Spotly con su IVA. Detalle en los{' '}
        <Link to="/terminos" className="font-semibold text-rose-700 underline underline-offset-2">términos</Link>.
      </>
    ),
  },
  {
    q: '¿Cuánto cobra Spotly?',
    a: <>Quien arrienda paga una comisión de 5 % + IVA sobre el arriendo. El propietario paga 10 % + IVA, que se descuenta de su depósito.</>,
  },
  {
    q: '¿Cuándo recibo mi dinero como propietario?',
    a: <>Cada martes depositamos los arriendos terminados hasta el lunes anterior, en la cuenta bancaria que registraste.</>,
  },
  {
    q: '¿Cuánto demora la verificación de identidad?',
    a: <>Un administrador revisa tus documentos en menos de 48 horas. Te avisamos por notificación cuando esté lista.</>,
  },
  {
    q: '¿Cómo pido ver o borrar mis datos?',
    a: (
      <>
        Usa el formulario de esta página y elige un tema de <strong>Privacidad</strong>. Más información en la{' '}
        <Link to="/privacidad" className="font-semibold text-rose-700 underline underline-offset-2">política de privacidad</Link>.
      </>
    ),
  },
];

const inputClass =
  'w-full rounded-xl border border-slate-300 bg-white px-3.5 py-2.5 text-sm text-slate-900 placeholder:text-slate-500 focus:outline-hidden focus:ring-2 focus:ring-rose-500 disabled:bg-slate-100 disabled:text-slate-400';
const labelClass = 'block text-xs font-bold text-slate-700';
const cardClass = 'space-y-5 rounded-3xl border border-slate-200 bg-white p-6 shadow-xs sm:p-7';

function CardTitle({ icon, title, text }: { icon: React.ReactNode; title: string; text: string }) {
  return (
    <div className="flex items-center gap-3 border-b border-slate-100 pb-3">
      <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl bg-rose-50 text-rose-600">{icon}</div>
      <div>
        <h2 className="text-base font-bold text-slate-900">{title}</h2>
        <p className="text-xs text-slate-500">{text}</p>
      </div>
    </div>
  );
}

const disputeStatusLabel = (status: string) =>
  status === 'resolved_refund'
    ? 'Resuelto · reembolso al arrendatario'
    : status === 'resolved_owner'
    ? 'Resuelto · a favor del propietario'
    : 'En revisión';

export const SupportPage: React.FC<SupportPageProps> = ({ onNavigate, onOpenAuth, embedded = false }) => {
  const { currentUser, reservations, disputes, createDispute } = useApp();
  const rutKey = (rut?: string) => (rut || '').replace(/[^0-9kK]/g, '').toUpperCase();
  const myRut = rutKey(currentUser?.rut);

  // ---------- Formulario de contacto (con o sin cuenta) ----------
  const [topic, setTopic] = useState<SupportTopic>('general');
  const [subject, setSubject] = useState('');
  const [message, setMessage] = useState('');
  const [name, setName] = useState('');
  const [email, setEmail] = useState('');
  const [sending, setSending] = useState(false);
  const [contactError, setContactError] = useState<string | null>(null);
  const [contactOk, setContactOk] = useState(false);
  const [tickets, setTickets] = useState<SupportTicket[]>([]);

  useEffect(() => {
    if (!currentUser) {
      setTickets([]);
      return;
    }
    let alive = true;
    listSupportTickets().then((list) => {
      if (alive) setTickets(list.filter((t) => t.userId === currentUser.id));
    });
    return () => {
      alive = false;
    };
  }, [currentUser]);

  const handleContact = async (e: React.FormEvent) => {
    e.preventDefault();
    setContactError(null);
    setContactOk(false);
    if (!currentUser && (name.trim().length < 2 || !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email.trim()))) {
      setContactError('Escribe tu nombre y un correo válido para poder responderte.');
      return;
    }
    if (message.trim().length < 10) {
      setContactError('Cuéntanos un poco más (mínimo 10 caracteres).');
      return;
    }
    setSending(true);
    const res = await submitSupportTicket({
      topic,
      subject: subject.trim() || topicLabel(topic),
      message: message.trim(),
      name: currentUser ? undefined : name.trim(),
      email: currentUser ? undefined : email.trim(),
    });
    setSending(false);
    if (!res.ok) {
      setContactError(res.error || 'No pudimos enviar tu mensaje.');
      return;
    }
    setContactOk(true);
    setSubject('');
    setMessage('');
    if (currentUser) listSupportTickets().then((list) => setTickets(list.filter((t) => t.userId === currentUser.id)));
  };

  const handleCloseTicket = async (id: string) => {
    const err = await closeSupportTicket(id);
    if (!err) setTickets((prev) => prev.map((t) => (t.id === id ? { ...t, status: 'closed' } : t)));
  };

  // ---------- Reclamos sobre una reserva (arrendatario o propietario) ----------
  const myReservations = useMemo(() => {
    if (!currentUser) return [];
    return reservations.filter(
      (r) =>
        r.tenantId === currentUser.id ||
        r.ownerId === currentUser.id ||
        (myRut && (rutKey(r.tenantRut) === myRut || rutKey(r.ownerRut) === myRut))
    );
  }, [reservations, currentUser, myRut]);

  const [selectedReservationId, setSelectedReservationId] = useState('');
  const selected: Reservation | undefined =
    myReservations.find((r) => r.id === selectedReservationId) || myReservations[0];
  const iAmOwner = Boolean(selected && currentUser && (selected.ownerId === currentUser.id || rutKey(selected.ownerRut) === myRut));
  const categories = iAmOwner ? OWNER_CATEGORIES : TENANT_CATEGORIES;
  const [problemCategory, setProblemCategory] = useState(TENANT_CATEGORIES[0]);
  const [problemComment, setProblemComment] = useState('');
  const [submittedDispute, setSubmittedDispute] = useState(false);
  const [disputeError, setDisputeError] = useState<string | null>(null);

  useEffect(() => {
    if (!categories.includes(problemCategory)) setProblemCategory(categories[0]);
  }, [categories, problemCategory]);

  const myDisputes = useMemo(() => {
    if (!currentUser) return [];
    return disputes.filter(
      (d) =>
        d.tenantId === currentUser.id ||
        d.ownerId === currentUser.id ||
        (myRut && (rutKey(d.tenantRut) === myRut || rutKey(d.ownerRut) === myRut))
    );
  }, [disputes, currentUser, myRut]);

  const handleSubmitDispute = (e: React.FormEvent) => {
    e.preventDefault();
    setDisputeError(null);
    setSubmittedDispute(false);
    if (!selected) {
      setDisputeError('Elige la reserva sobre la que quieres reclamar.');
      return;
    }
    if (problemComment.trim().length < 10) {
      setDisputeError('Cuéntanos qué pasó (mínimo 10 caracteres).');
      return;
    }
    const created = createDispute(selected.id, problemComment.trim(), { problemCategory });
    if (created) {
      setSubmittedDispute(true);
      setProblemComment('');
    }
  };

  const Heading = embedded ? 'h2' : 'h1';

  return (
    <div className={embedded ? 'space-y-6' : 'mx-auto max-w-6xl space-y-6 px-4 py-4 pb-20 sm:px-0'}>
      <div className="space-y-1.5 rounded-3xl border border-slate-200 bg-white p-6 shadow-xs sm:p-8">
        <div className="inline-flex items-center gap-1.5 rounded-full border border-rose-200 bg-rose-50 px-3 py-1 text-xs font-bold text-rose-800">
          <HelpCircle className="h-3.5 w-3.5 text-rose-600" /> Ayuda y soporte
        </div>
        <Heading className={`${embedded ? 'text-xl sm:text-2xl' : 'text-2xl sm:text-3xl'} font-bold tracking-tight text-slate-900`}>
          ¿En qué te ayudamos?
        </Heading>
        <p className="max-w-2xl text-sm text-slate-600">
          Escríbenos por cualquier tema, tengas cuenta o no. Si tuviste un problema con una reserva, abre un reclamo y lo revisamos con ambas partes.
        </p>
      </div>

      {currentUser?.verificationStatus === 'rejected' && (
        <div className="flex flex-col justify-between gap-4 rounded-3xl border-2 border-rose-200 bg-rose-50 p-5 sm:flex-row sm:items-center sm:p-6">
          <div className="flex items-start gap-3.5">
            <AlertCircle className="mt-0.5 h-6 w-6 shrink-0 text-rose-600" />
            <div className="space-y-1 text-sm text-rose-900">
              <p className="font-bold">Tu verificación fue rechazada</p>
              <p className="text-rose-800">
                Motivo: {currentUser.kycRejectionReason || currentUser.kycData?.rejectionReason || 'Los documentos no se leen bien o tienen observaciones.'}
              </p>
            </div>
          </div>
          <button
            type="button"
            onClick={() => onNavigate('onboarding')}
            className="flex shrink-0 items-center gap-1.5 rounded-xl bg-rose-600 px-4 py-2.5 text-xs font-bold text-white transition hover:bg-rose-700"
          >
            Corregir verificación <ArrowRight className="h-3.5 w-3.5" />
          </button>
        </div>
      )}

      <div className="grid grid-cols-1 items-start gap-6 lg:grid-cols-12">
        {/* Formulario de contacto */}
        <section className={`${cardClass} lg:col-span-7`} aria-labelledby="contact-title">
          <div className="flex items-center gap-3 border-b border-slate-100 pb-3">
            <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl bg-rose-50 text-rose-600">
              <Mail className="h-5 w-5" />
            </div>
            <div>
              <h2 id="contact-title" className="text-base font-bold text-slate-900">Escríbenos</h2>
              <p className="text-xs text-slate-500">Te respondemos a tu correo en menos de 48 horas.</p>
            </div>
          </div>

          {contactOk && (
            <p role="status" className="flex items-start gap-2 rounded-2xl border border-emerald-200 bg-emerald-50 p-4 text-sm text-emerald-900">
              <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-emerald-600" />
              Recibimos tu mensaje. Te responderemos a {currentUser ? currentUser.email : email.trim()}.
            </p>
          )}
          {contactError && (
            <p role="alert" className="flex items-start gap-2 rounded-2xl border border-rose-200 bg-rose-50 p-3.5 text-sm text-rose-700">
              <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" /> {contactError}
            </p>
          )}

          <form onSubmit={handleContact} className="space-y-4" noValidate>
            {!currentUser && (
              <div className="grid gap-4 sm:grid-cols-2">
                <div className="space-y-1.5">
                  <label htmlFor="contact-name" className={labelClass}>Tu nombre</label>
                  <input id="contact-name" autoComplete="name" value={name} onChange={(e) => setName(e.target.value)} className={inputClass} maxLength={120} />
                </div>
                <div className="space-y-1.5">
                  <label htmlFor="contact-email" className={labelClass}>Tu correo</label>
                  <input id="contact-email" type="email" autoComplete="email" value={email} onChange={(e) => setEmail(e.target.value)} className={inputClass} maxLength={254} />
                </div>
              </div>
            )}
            <div className="grid gap-4 sm:grid-cols-2">
              <div className="space-y-1.5">
                <label htmlFor="contact-topic" className={labelClass}>Tema</label>
                <select id="contact-topic" value={topic} onChange={(e) => setTopic(e.target.value as SupportTopic)} className={inputClass}>
                  {SUPPORT_TOPICS.map((t) => (
                    <option key={t.value} value={t.value}>{t.label}</option>
                  ))}
                </select>
              </div>
              <div className="space-y-1.5">
                <label htmlFor="contact-subject" className={labelClass}>Asunto <span className="font-normal text-slate-500">(opcional)</span></label>
                <input id="contact-subject" value={subject} onChange={(e) => setSubject(e.target.value)} className={inputClass} maxLength={200} />
              </div>
            </div>
            <div className="space-y-1.5">
              <label htmlFor="contact-message" className={labelClass}>Tu mensaje</label>
              <textarea id="contact-message" rows={5} value={message} onChange={(e) => setMessage(e.target.value)} className={`${inputClass} resize-y`} maxLength={4000} />
            </div>
            {topic === 'privacy_delete' && (
              <p className="rounded-xl bg-slate-50 px-3 py-2 text-xs text-slate-600">
                Al eliminar tu cuenta borramos tus datos personales. Las reservas, pagos y contratos se guardan sin tus datos de contacto porque la ley lo exige. Si tienes reservas pendientes o próximas, primero deben terminar o cancelarse.
              </p>
            )}
            <button
              type="submit"
              disabled={sending}
              className="flex w-full items-center justify-center gap-2 rounded-2xl bg-rose-600 py-3.5 text-sm font-bold text-white shadow-md transition hover:bg-rose-700 disabled:opacity-60"
            >
              <Send className="h-4 w-4" /> {sending ? 'Enviando…' : 'Enviar mensaje'}
            </button>
            <p className="text-xs text-slate-500">
              Usamos tus datos solo para responderte. Más información en la{' '}
              <Link to="/privacidad" className="font-semibold text-rose-700 underline underline-offset-2">política de privacidad</Link>.
            </p>
          </form>
        </section>

        {/* Preguntas frecuentes */}
        <section className={`${cardClass} lg:col-span-5`}>
          <CardTitle icon={<HelpCircle className="h-5 w-5" />} title="Preguntas frecuentes" text="Puede que tu respuesta esté aquí." />
          <div className="divide-y divide-slate-100">
            {FAQ.map((item) => (
              <details key={item.q} className="group py-3">
                <summary className="flex min-h-[44px] cursor-pointer list-none items-center justify-between gap-3 text-sm font-semibold text-slate-900">
                  {item.q}
                  <ArrowRight className="h-4 w-4 shrink-0 text-slate-400 transition group-open:rotate-90" />
                </summary>
                <p className="pt-1 text-sm leading-relaxed text-slate-600">{item.a}</p>
              </details>
            ))}
          </div>
        </section>
      </div>

      {!currentUser ? (
        <section className="flex flex-col items-start justify-between gap-4 rounded-3xl border border-slate-200 bg-white p-6 shadow-xs sm:flex-row sm:items-center sm:p-7">
          <div className="flex items-start gap-3">
            <MessageSquareWarning className="mt-0.5 h-6 w-6 shrink-0 text-rose-600" />
            <div>
              <h2 className="text-base font-bold text-slate-900">¿Problema con una reserva?</h2>
              <p className="text-sm text-slate-600">Inicia sesión para abrir un reclamo sobre una reserva tuya, como arrendatario o como propietario.</p>
            </div>
          </div>
          <div className="flex w-full shrink-0 gap-2 sm:w-auto">
            <button
              type="button"
              onClick={() => onOpenAuth?.('login', 'Inicia sesión para abrir un reclamo.')}
              className="flex-1 rounded-xl bg-slate-900 px-5 py-3 text-sm font-bold text-white hover:bg-black sm:flex-none"
            >
              Iniciar sesión
            </button>
            <button
              type="button"
              onClick={() => onOpenAuth?.('register', 'Crea tu cuenta para reservar y abrir reclamos.')}
              className="flex-1 rounded-xl border border-slate-300 bg-white px-5 py-3 text-sm font-bold text-slate-800 hover:bg-slate-50 sm:flex-none"
            >
              Crear cuenta
            </button>
          </div>
        </section>
      ) : (
        <div className="grid grid-cols-1 items-start gap-6 lg:grid-cols-12">
          {/* Reclamo sobre una reserva */}
          <section className={`${cardClass} lg:col-span-6`} aria-labelledby="dispute-title">
            <div className="flex items-center gap-3 border-b border-slate-100 pb-3">
              <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl bg-rose-50 text-rose-600">
                <MessageSquareWarning className="h-5 w-5" />
              </div>
              <div>
                <h2 id="dispute-title" className="text-base font-bold text-slate-900">Reclamo sobre una reserva</h2>
                <p className="text-xs text-slate-500">Lo revisamos con ambas partes y decidimos sobre la garantía y el depósito.</p>
              </div>
            </div>

            {submittedDispute && (
              <p role="status" className="flex items-start gap-2 rounded-2xl border border-emerald-200 bg-emerald-50 p-4 text-sm text-emerald-900">
                <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-emerald-600" />
                Registramos tu reclamo. Le avisamos a la otra parte y verás la decisión en «Mis reclamos».
              </p>
            )}
            {disputeError && (
              <p role="alert" className="flex items-start gap-2 rounded-2xl border border-rose-200 bg-rose-50 p-3.5 text-sm text-rose-700">
                <AlertCircle className="mt-0.5 h-4 w-4 shrink-0" /> {disputeError}
              </p>
            )}

            {myReservations.length === 0 ? (
              <div className="space-y-2 rounded-2xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-900">
                <p className="font-bold">Aún no tienes reservas</p>
                <p className="text-amber-800">Los reclamos se abren sobre una reserva, como arrendatario o como propietario. Para cualquier otra cosa, usa el formulario «Escríbenos».</p>
                <button
                  type="button"
                  onClick={() => onNavigate('home')}
                  className="inline-flex items-center gap-1.5 rounded-xl bg-amber-600 px-3.5 py-2 text-xs font-bold text-white transition hover:bg-amber-700"
                >
                  Explorar espacios <ArrowRight className="h-3.5 w-3.5" />
                </button>
              </div>
            ) : (
              <form onSubmit={handleSubmitDispute} className="space-y-4">
                <div className="space-y-1.5">
                  <label htmlFor="dispute-reservation" className={labelClass}>Reserva</label>
                  <select
                    id="dispute-reservation"
                    value={selected?.id || ''}
                    onChange={(e) => setSelectedReservationId(e.target.value)}
                    className={inputClass}
                  >
                    {myReservations.map((r) => {
                      const owner = r.ownerId === currentUser.id || rutKey(r.ownerRut) === myRut;
                      return (
                        <option key={r.id} value={r.id}>
                          {r.spaceTitle} · {r.startDate} · {formatClp(r.totalClp)} {owner ? '(tu espacio)' : '(arrendaste)'}
                        </option>
                      );
                    })}
                  </select>
                </div>
                <div className="space-y-1.5">
                  <label htmlFor="dispute-category" className={labelClass}>Qué pasó</label>
                  <select id="dispute-category" value={problemCategory} onChange={(e) => setProblemCategory(e.target.value)} className={inputClass}>
                    {categories.map((c) => (
                      <option key={c} value={c}>{c}</option>
                    ))}
                  </select>
                </div>
                <div className="space-y-1.5">
                  <label htmlFor="dispute-comment" className={labelClass}>Cuéntanos el detalle</label>
                  <textarea
                    id="dispute-comment"
                    rows={4}
                    value={problemComment}
                    onChange={(e) => setProblemComment(e.target.value)}
                    placeholder={iAmOwner ? 'Ej.: al terminar la reserva encontramos una silla rota y la sala sucia.' : 'Ej.: el proyector no funcionaba y avisamos al propietario al llegar.'}
                    className={`${inputClass} resize-y`}
                    maxLength={4000}
                  />
                </div>
                <button
                  type="submit"
                  className="flex w-full items-center justify-center gap-2 rounded-2xl bg-rose-600 py-3.5 text-sm font-bold text-white shadow-md transition hover:bg-rose-700"
                >
                  <Send className="h-4 w-4" /> Abrir reclamo
                </button>
              </form>
            )}
          </section>

          {/* Seguimiento */}
          <section className={`${cardClass} lg:col-span-6`} aria-labelledby="history-title">
            <div className="flex items-center gap-3 border-b border-slate-100 pb-3">
              <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-2xl bg-indigo-50 text-indigo-600">
                <ShieldCheck className="h-5 w-5" />
              </div>
              <div>
                <h2 id="history-title" className="text-base font-bold text-slate-900">Mis reclamos y mensajes</h2>
                <p className="text-xs text-slate-500">Estado y respuesta de Spotly.</p>
              </div>
            </div>

            {myDisputes.length === 0 && tickets.length === 0 ? (
              <p className="rounded-2xl border border-slate-100 bg-slate-50/70 px-4 py-10 text-center text-sm text-slate-500">
                No tienes reclamos ni mensajes todavía.
              </p>
            ) : (
              <div className="max-h-[620px] space-y-4 overflow-y-auto pr-1">
                {myDisputes.map((d) => {
                  const resolved = d.status === 'resolved_refund' || d.status === 'resolved_owner';
                  const iOwn = d.ownerId === currentUser.id || rutKey(d.ownerRut) === myRut;
                  const openedByMe = d.openedBy ? d.openedBy === currentUser.id : !iOwn;
                  return (
                    <article key={d.id} className="space-y-3 rounded-2xl border border-slate-200 bg-slate-50/60 p-4 sm:p-5">
                      <div className="flex flex-wrap items-center justify-between gap-2">
                        <span className="rounded-full bg-rose-50 px-2.5 py-0.5 text-xs font-bold text-rose-800">Reclamo</span>
                        <span className={`rounded-full px-2.5 py-0.5 text-xs font-bold ${resolved ? 'bg-emerald-100 text-emerald-800' : 'bg-amber-100 text-amber-900'}`}>
                          {disputeStatusLabel(d.status)}
                        </span>
                      </div>
                      <h3 className="flex items-center gap-2 text-sm font-bold text-slate-900">
                        <Building2 className="h-4 w-4 shrink-0 text-slate-500" /> {d.spaceTitle}
                      </h3>
                      <div className="space-y-1 rounded-xl border border-slate-200 bg-white p-3.5 text-sm">
                        <p className="text-xs font-bold text-slate-500">{openedByMe ? 'Lo que reportaste' : `Reportado por ${iOwn ? 'el arrendatario' : 'el propietario'}`}</p>
                        <p className="leading-relaxed text-slate-800">{d.reason}</p>
                      </div>
                      <div className="flex flex-wrap items-center justify-between gap-2 text-xs text-slate-500">
                        <span>
                          {iOwn ? 'Arrendatario' : 'Propietario'}:{' '}
                          <strong className="text-slate-700">{iOwn ? d.tenantName : d.ownerName}</strong> (
                          <Sensitive kind="rut" value={iOwn ? d.tenantRut : d.ownerRut} />)
                        </span>
                        <span className="flex items-center gap-1">
                          <Clock className="h-3 w-3" /> {new Date(d.createdAt).toLocaleDateString('es-CL')} · {formatClp(d.amountClp)}
                        </span>
                      </div>
                      {resolved && d.resolutionNotes && (
                        <p className="rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-950">
                          <strong>Decisión de Spotly:</strong> {d.resolutionNotes}
                        </p>
                      )}
                    </article>
                  );
                })}
                {tickets.map((t) => (
                  <article key={t.id} className="space-y-3 rounded-2xl border border-slate-200 bg-white p-4 sm:p-5">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <span className="rounded-full bg-slate-100 px-2.5 py-0.5 text-xs font-bold text-slate-700">{topicLabel(t.topic)}</span>
                      <span className={`rounded-full px-2.5 py-0.5 text-xs font-bold ${t.status === 'resolved' ? 'bg-emerald-100 text-emerald-800' : t.status === 'closed' ? 'bg-slate-100 text-slate-600' : 'bg-amber-100 text-amber-900'}`}>
                        {TICKET_STATUS_LABEL[t.status]}
                      </span>
                    </div>
                    <h3 className="text-sm font-bold text-slate-900">{t.subject}</h3>
                    <p className="whitespace-pre-line text-sm text-slate-700">{t.message}</p>
                    {t.adminReply && (
                      <p className="whitespace-pre-line rounded-xl border border-emerald-200 bg-emerald-50 p-3 text-sm text-emerald-950">
                        <strong>Respuesta de Spotly:</strong> {t.adminReply}
                      </p>
                    )}
                    <div className="flex items-center justify-between gap-2 text-xs text-slate-500">
                      <span className="flex items-center gap-1"><Clock className="h-3 w-3" /> {new Date(t.createdAt).toLocaleDateString('es-CL')}</span>
                      {t.status !== 'closed' && (
                        <button
                          type="button"
                          onClick={() => handleCloseTicket(t.id)}
                          className="min-h-[32px] rounded-lg px-2 font-semibold text-slate-600 hover:bg-slate-100 hover:text-slate-900"
                        >
                          Marcar como resuelto
                        </button>
                      )}
                    </div>
                  </article>
                ))}
              </div>
            )}
          </section>
        </div>
      )}
    </div>
  );
};
