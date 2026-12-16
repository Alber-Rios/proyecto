// Descripción en español de cada evento de la bitácora de auditoría.
import { formatClp } from './formatters.ts';

type Details = Record<string, any>;

const RES_STATUS: Record<string, string> = {
  pending: 'por aprobar',
  confirmed: 'confirmada',
  completed: 'finalizada',
  cancelled: 'cancelada',
  rejected: 'rechazada',
};
const SPACE_STATUS: Record<string, string> = {
  active: 'activo',
  pending_approval: 'en revisión',
  paused: 'pausado',
  deleted: 'eliminado',
};
const ROLE: Record<string, string> = { tenant: 'arrendatario', owner: 'propietario', admin: 'administrador' };
const DISPUTE: Record<string, string> = {
  pending: 'pendiente',
  investigating: 'en revisión',
  resolved_tenant: 'resuelto a favor del arrendatario',
  resolved_owner: 'resuelto a favor del propietario',
  resolved: 'resuelto',
  rejected: 'rechazado',
};

const clp = (v: unknown) => (v === undefined || v === null || v === '' ? '' : formatClp(Number(v)));
const label = (map: Record<string, string>, v: unknown) => map[String(v)] || String(v ?? '—');

export const CATEGORY_LABEL: Record<string, string> = {
  pagos: 'Pagos',
  reservas: 'Reservas',
  accesos: 'Accesos',
  identidad: 'Identidad',
  espacios: 'Espacios',
  reclamos: 'Reclamos',
  administracion: 'Administración',
  otros: 'Otros',
};

export const SEVERITY_LABEL: Record<string, string> = {
  info: 'Informativo',
  warning: 'Advertencia',
  security: 'Seguridad',
  critical: 'Crítico',
};

export function describeAudit(action: string, d: Details = {}): string {
  switch (action) {
    case 'USER_REGISTERED_SUPABASE':
      return 'Se creó una cuenta';
    case 'SIGNUP_CODE_SENT':
      return `Se envió el código de verificación${d.email ? ` a ${d.email}` : ''}`;
    case 'EMAIL_VERIFIED':
      return 'Verificó su correo';
    case 'USER_LOGGED_IN':
      return d.remember ? 'Inició sesión (mantener sesión)' : 'Inició sesión';
    case 'USER_LOGGED_OUT':
      return 'Cerró sesión';
    case 'LOGIN_FAILED':
      return `Inicio de sesión fallido${d.email ? ` con ${d.email}` : ''}`;
    case 'LOGIN_BLOCKED_SUSPENDED':
      return 'Una cuenta suspendida intentó ingresar';
    case 'ACCOUNT_TEMPORARILY_LOCKED':
      return `Bloqueo temporal por intentos fallidos${d.email ? ` (${d.email})` : ''}`;
    case 'PASSWORD_RESET_REQUESTED':
      return 'Pidió recuperar su contraseña';
    case 'PASSWORD_RESET_COMPLETED':
      return 'Cambió su contraseña con el enlace de recuperación';
    case 'KYC_SUBMITTED':
      return 'Envió su verificación de identidad';
    case 'KYC_APPROVED':
      return 'Se aprobó una verificación de identidad';
    case 'KYC_REJECTED':
      return `Se rechazó una verificación de identidad${d.reason ? `: ${d.reason}` : ''}`;
    case 'SPACE_PUBLISHED':
      return `Publicó el espacio «${d.title || d.spaceId}»`;
    case 'SPACE_STATUS_CHANGED':
      return `Espacio ${label(SPACE_STATUS, d.from)} → ${label(SPACE_STATUS, d.to)}`;
    case 'SPACE_PRICES_CHANGED':
      return 'Cambió los precios de un espacio';
    case 'SPACE_ARCHIVED':
      return 'Se archivó un espacio con reservas';
    case 'SPACE_DELETED':
      return `Se eliminó el espacio${d.title ? ` «${d.title}»` : ''}`;
    case 'RESERVATION_CREATED': {
      const rate = Number(d.ownerCommissionRate);
      const commission = Number.isFinite(rate) && d.ownerCommissionRate !== undefined ? ` · comisión propietario ${Math.round(rate * 1000) / 10} %` : '';
      return `Reserva creada por ${clp(d.totalClp)}${commission}`;
    }
    case 'RESERVATION_STATUS_CHANGED': {
      const refund = Number(d.refundAmountClp) > 0 ? ` · reembolso ${clp(d.refundAmountClp)}` : '';
      return `Reserva ${label(RES_STATUS, d.from)} → ${label(RES_STATUS, d.to)}${refund}`;
    }
    case 'CONTRACT_SIGNED':
      return 'Se firmó un contrato digital';
    case 'PAYMENT_CREATED':
      return `Se inició un pago de ${clp(d.amountClp)}`;
    case 'PAYMENT_AUTHORIZED':
      return `Pago aprobado por ${clp(d.amountClp)}${d.provider === 'oneclick_mall' ? ' (tarjeta guardada)' : ''}`;
    case 'PAYMENT_FAILED':
      return `Pago rechazado por el banco (${clp(d.amountClp)})`;
    case 'PAYMENT_ABORTED':
      return 'El arrendatario abandonó el pago';
    case 'PAYMENT_REFUNDED':
      return `Pago reembolsado completo (${clp(d.refundedClp || d.amountClp)})`;
    case 'PAYMENT_PARTIALLY_REFUNDED':
      return `Reembolso parcial de ${clp(d.refundedClp)}`;
    case 'PAYOUT_CREATED':
      return `Liquidación generada: ${clp(d.amountClp)} para el propietario (comisión ${clp(d.ownerCommissionClp)})`;
    case 'PAYOUT_PAID':
      return `Liquidación transferida: ${clp(d.amountClp)}${d.transferReference ? ` · ref. ${d.transferReference}` : ''}`;
    case 'PAYOUT_ON_HOLD':
      return 'Liquidación retenida';
    case 'PAYOUT_CANCELLED':
      return 'Liquidación anulada';
    case 'PAYOUT_PENDING':
      return 'Liquidación vuelve a pendiente';
    case 'TAX_DOCUMENT_ISSUED':
      return `${Number(d.docType) === 61 ? 'Nota de crédito' : Number(d.docType) === 33 ? 'Factura' : 'Boleta'} simulada N° ${d.folio} por ${d.concept === 'comision_propietario' ? 'la comisión del propietario' : 'la comisión del arrendatario'}: ${clp(d.totalClp)}`;
    case 'TAX_STATUS_CHECKED':
      return 'Consultó su situación tributaria';
    case 'ADMIN_SPACE_APPROVED':
      return `Administración aprobó y publicó el espacio «${d.title ?? ''}»${d.taxOk ? ' (con su carpeta tributaria al día)' : ''}`;
    case 'ADMIN_SPACE_MODERATED':
      return `Administración ${d.action === 'pause' ? 'pausó' : d.action === 'delete' ? 'eliminó' : 'reactivó'} el espacio «${d.title ?? ''}»${d.note ? `: ${d.note}` : ''}`;
    case 'ADMIN_SPACE_REJECTED':
      return `Administración rechazó el espacio «${d.title ?? ''}»${d.note ? `: ${d.note}` : ''}`;
    case 'TAX_CERTIFICATE_SUBMITTED':
      return 'Subió su carpeta tributaria del SII para revisión';
    case 'TAX_CERTIFICATE_REJECTED':
      return `Administración rechazó la carpeta tributaria${d.note ? `: ${d.note}` : ''}`;
    case 'TAX_STATUS_SET_BY_ADMIN':
      return `Administración revisó la situación tributaria: ${d.hasActivity ? (d.upToDate ? 'inicio de actividades al día' : 'inicio de actividades con incumplimientos') : 'sin inicio de actividades'}`;
    case 'TAX_EXEMPTION_DECLARED':
      return 'Declaró que su actividad no está sujeta a iniciar actividades (Ley 21.713)';
    case 'TAX_IVA_WITHHELD':
      return `Anticipo de IVA retenido en la liquidación: ${clp(d.withheldClp)} (${Math.round(Number(d.rate) * 100)} %, Ley 21.713)`;
    case 'PAYOUT_BATCH_PAID':
      return `Depósito del martes${d.provider && d.provider !== 'manual' ? ` (automático, ${d.provider})` : ''}: ${clp(d.amountClp)} por ${d.count ?? '—'} arriendo${Number(d.count) === 1 ? '' : 's'}${d.transferReference ? ` · ref. ${d.transferReference}` : ''}`;
    case 'PAYOUT_AUTO_RUN':
      return `Depósito automático: ${d.sent ?? 0} depositado${Number(d.sent) === 1 ? '' : 's'} (${clp(d.sentClp)})${Number(d.failed) ? `, ${d.failed} con error` : ''}`;
    case 'PAYOUT_AUTO_FAILED':
      return `Falló un depósito automático (${clp(d.amountClp)}): ${d.error || 'sin detalle'} · intento ${d.attempts ?? '—'}`;
    case 'BANK_ACCOUNT_SAVED':
      return `${d.new ? 'Registró' : 'Cambió'} su cuenta bancaria (${d.bank || 'banco'}${d.accountLast4 ? ` ···${d.accountLast4}` : ''})`;
    case 'BANK_ACCOUNT_DELETED':
      return 'Eliminó su cuenta bancaria';
    case 'REFUND_TRANSFER_REQUESTED':
      return `Devolución por transferencia de ${clp(d.amountClp)}${d.reason ? ` · ${d.reason}` : ''}`;
    case 'REFUND_TRANSFER_PENDING':
      return 'Devolución lista para transferir (ya tiene datos bancarios)';
    case 'REFUND_TRANSFER_PAID':
      return `Devolución transferida: ${clp(d.amountClp)}${d.transferReference ? ` · ref. ${d.transferReference}` : ''}`;
    case 'DISPUTE_OPENED':
      return 'Se abrió un reclamo';
    case 'SUPPORT_TICKET_CREATED':
      return 'Llegó un mensaje de soporte';
    case 'DISPUTE_STATUS_CHANGED':
      return `Reclamo ${label(DISPUTE, d.from)} → ${label(DISPUTE, d.to)}`;
    case 'REPORT_CREATED':
      return 'Se reportó un usuario o publicación';
    case 'ROLE_CHANGED':
      return `Rol ${label(ROLE, d.from)} → ${label(ROLE, d.to)}`;
    case 'ADMIN_USER_SUSPENDED':
      return `Administración suspendió una cuenta${d.reason ? `: ${d.reason}` : ''}`;
    case 'ADMIN_USER_REACTIVATED':
      return `Administración reactivó una cuenta${d.reason ? `: ${d.reason}` : ''}`;
    case 'ADMIN_USER_ANONYMIZED':
      return d.reason ? `Administración eliminó una cuenta: ${d.reason}` : 'Se anonimizó una cuenta a solicitud del titular';
    case 'PLATFORM_SETTINGS_CHANGED':
      return 'Se cambiaron las comisiones de la plataforma';
    case 'AUDIT_CHAIN_VERIFIED':
      return `Integridad verificada: ${d.checked ?? '—'} registros en orden`;
    case 'AUDIT_CHAIN_BROKEN':
      return `Integridad rota en el registro n.º ${d.brokenSeq ?? '—'}`;
    default:
      if (action.startsWith('REPORT_')) return `Reporte ${action.slice(7).toLowerCase().replace(/_/g, ' ')}`;
      if (action.startsWith('PAYMENT_')) return `Pago: ${action.slice(8).toLowerCase().replace(/_/g, ' ')}`;
      return action.toLowerCase().replace(/_/g, ' ');
  }
}

const DETAIL_LABEL: Record<string, string> = {
  reservationId: 'Reserva',
  spaceId: 'Espacio',
  paymentId: 'Pago',
  payoutId: 'Liquidación',
  disputeId: 'Reclamo',
  targetUserId: 'Usuario afectado',
  ownerId: 'Propietario',
  userId: 'Usuario',
  email: 'Correo',
  buyOrder: 'Orden de compra',
  authorizationCode: 'Código de autorización',
  responseCode: 'Código de respuesta',
  provider: 'Medio de pago',
  amountClp: 'Monto',
  totalClp: 'Total',
  subtotalClp: 'Arriendo',
  tenantFeeClp: 'Cargo arrendatario',
  ownerCommissionRate: 'Comisión propietario (tasa)',
  ownerCommissionClp: 'Comisión propietario',
  ownerCommissionReason: 'Motivo de la tasa',
  discountClp: 'Descuento',
  refundAmountClp: 'Reembolso',
  refundedClp: 'Reembolsado',
  grossClp: 'Arriendo bruto',
  paymentStatus: 'Estado del pago',
  transferReference: 'Referencia de transferencia',
  refundTransferId: 'Devolución',
  week: 'Martes de depósito',
  count: 'Arriendos',
  bank: 'Banco',
  accountLast4: 'Cuenta (últimos 4)',
  accountType: 'Tipo de cuenta',
  from: 'Antes',
  to: 'Después',
  reason: 'Motivo',
  period: 'Período',
  title: 'Título',
  status: 'Estado',
  method: 'Método',
  remember: 'Mantener sesión',
  failedAttempts: 'Intentos fallidos',
  ipAttempts: 'Intentos desde la IP',
  checked: 'Registros revisados',
  brokenSeq: 'Registro alterado',
};

/** Pares etiqueta/valor legibles para el detalle de un evento. */
export function auditDetailRows(d: Details = {}): { key: string; label: string; value: string }[] {
  return Object.entries(d)
    .filter(([, v]) => v !== null && v !== undefined && v !== '')
    .map(([key, v]) => {
      let value: string;
      if (typeof v === 'object') value = JSON.stringify(v);
      else if (/Clp$/.test(key)) value = formatClp(Number(v));
      else if (key === 'ownerCommissionRate') value = `${Math.round(Number(v) * 1000) / 10} %`;
      else if (typeof v === 'boolean') value = v ? 'Sí' : 'No';
      else value = String(v);
      return { key, label: DETAIL_LABEL[key] || key, value };
    });
}

/** La entidad principal del evento, para mostrar y buscar. */
export function auditEntity(d: Details = {}): string | null {
  return d.reservationId || d.payoutId || d.paymentId || d.spaceId || d.disputeId || d.targetUserId || null;
}
