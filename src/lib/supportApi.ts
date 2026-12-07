// Formulario de contacto y bandeja de soporte (tabla support_tickets).
// Cualquiera puede escribir, con o sin cuenta, mediante submit_support_ticket().
import { isSupabaseConfigured, supabase } from './supabase.ts';

export type SupportTopic =
  | 'general'
  | 'account'
  | 'payments'
  | 'technical'
  | 'privacy_access'
  | 'privacy_delete'
  | 'other';

export const SUPPORT_TOPICS: Array<{ value: SupportTopic; label: string }> = [
  { value: 'general', label: 'Consulta general' },
  { value: 'account', label: 'Mi cuenta o verificación' },
  { value: 'payments', label: 'Pagos, reembolsos o depósitos' },
  { value: 'technical', label: 'Algo no funciona en la página' },
  { value: 'privacy_access', label: 'Privacidad: ver o corregir mis datos' },
  { value: 'privacy_delete', label: 'Privacidad: eliminar mi cuenta' },
  { value: 'other', label: 'Otro tema' },
];

export const topicLabel = (t: string) => SUPPORT_TOPICS.find((x) => x.value === t)?.label || 'Consulta';

export type TicketStatus = 'open' | 'in_progress' | 'resolved' | 'closed';

export const TICKET_STATUS_LABEL: Record<TicketStatus, string> = {
  open: 'Recibida',
  in_progress: 'En revisión',
  resolved: 'Respondida',
  closed: 'Cerrada',
};

export interface SupportTicket {
  id: string;
  userId?: string;
  reservationId?: string;
  topic: SupportTopic;
  contactName: string;
  contactEmail: string;
  subject: string;
  message: string;
  status: TicketStatus;
  adminReply?: string;
  repliedAt?: string;
  createdAt: string;
}

const mapTicket = (r: any): SupportTicket => ({
  id: r.id,
  userId: r.user_id || undefined,
  reservationId: r.reservation_id || undefined,
  topic: r.topic,
  contactName: r.contact_name,
  contactEmail: r.contact_email,
  subject: r.subject,
  message: r.message,
  status: r.status,
  adminReply: r.admin_reply || undefined,
  repliedAt: r.replied_at || undefined,
  createdAt: r.created_at,
});

/** Mensaje de la base sin el prefijo técnico. */
const clean = (msg: string) => msg.replace(/^.*?ERROR:\s*/i, '').trim();

export async function submitSupportTicket(input: {
  topic: SupportTopic;
  subject: string;
  message: string;
  name?: string;
  email?: string;
  reservationId?: string;
}): Promise<{ ok: boolean; id?: string; error?: string }> {
  if (!isSupabaseConfigured()) return { ok: true, id: `tkt_local_${Date.now()}` };
  const { data, error } = await supabase.rpc('submit_support_ticket', {
    p_topic: input.topic,
    p_subject: input.subject,
    p_message: input.message,
    p_name: input.name || null,
    p_email: input.email || null,
    p_reservation_id: input.reservationId || null,
  });
  if (error) return { ok: false, error: clean(error.message) || 'No pudimos enviar tu mensaje. Inténtalo de nuevo.' };
  return { ok: true, id: String(data) };
}

/** Solicitudes visibles para quien consulta: las propias, o todas si es admin. */
export async function listSupportTickets(): Promise<SupportTicket[]> {
  if (!isSupabaseConfigured()) return [];
  const { data, error } = await supabase
    .from('support_tickets')
    .select('*')
    .order('created_at', { ascending: false })
    .limit(300);
  if (error) {
    console.warn('No se pudieron cargar las solicitudes de soporte:', error.message);
    return [];
  }
  return (data || []).map(mapTicket);
}

export async function closeSupportTicket(id: string): Promise<string | null> {
  if (!isSupabaseConfigured()) return null;
  const { error } = await supabase.from('support_tickets').update({ status: 'closed' }).eq('id', id);
  return error ? clean(error.message) : null;
}

export async function adminUpdateSupportTicket(
  id: string,
  updates: { status?: TicketStatus; adminReply?: string }
): Promise<string | null> {
  if (!isSupabaseConfigured()) return null;
  const row: Record<string, unknown> = {};
  if (updates.status) row.status = updates.status;
  if (updates.adminReply !== undefined) row.admin_reply = updates.adminReply;
  const { error } = await supabase.from('support_tickets').update(row).eq('id', id);
  return error ? clean(error.message) : null;
}
