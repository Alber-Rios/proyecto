-- ==============================================================================
-- SPOTLY CHILE · ESQUEMA COMPLETO DE BASE DE DATOS (script único)
-- ==============================================================================
-- Crea desde cero todo el esquema: tablas, índices, funciones, disparadores,
-- seguridad por filas (RLS), permisos, Storage y tiempo real.
--
-- Incluye: categorías de espacio en español, garantía opcional solo en arriendos
-- mensuales, billetera de tarjetas (Transbank Oneclick Mall), anti-sobreventa,
-- pagos Webpay Plus, contratos SHA-256, auditoría de solo adición, valoraciones,
-- favoritos, notificaciones, KYC, reportes, descuentos, KPI, bloqueos de calendario,
-- liquidaciones a propietarios, reembolsos, consentimientos, soporte, anonimización
-- de cuentas y mantenimiento automático con pg_cron.
--
-- También incluye (octubre 2026):
--   · Registro con verificación de correo: la cuenta se crea sin activar y se activa
--     al ingresar el código enviado por correo (/api/auth). Las cuentas sin verificar
--     se eliminan a las 24 h (purge_unconfirmed_accounts en run_maintenance).
--     check_signup_availability y auth_account_status solo las ejecuta el backend.
--   · Registro sin duplicados: RPC check_signup_availability(correo, rut) para el
--     formulario + índice único de RUT normalizado (12.345.678-5 = 123456785).
--   · Tiempo real con carga mínima: trigger broadcast_change que avisa
--     { table, op } por canales privados (catalog, space:<id>, user:<uuid>, admin)
--     y la política spotly_realtime_read que controla quién escucha cada canal.
--   · Permisos de request_ip(), request_user_agent() e is_trusted_context() para
--     los triggers de contratos, consentimientos y auditoría (firma de contratos).
--
-- Y (noviembre 2026), ya incluido aquí; no hay otros scripts que correr:
--   · Solicitudes que vencen solas si el propietario no responde a tiempo.
--   · Cancelación según 24 horas: 24 h o más antes del inicio se devuelve todo;
--     con menos de 24 h solo se cobra la comisión.
--   · Precio con IVA sumado: arriendo + IVA del arriendo (19 %, solo amoblado o
--     equipado) + comisión Spotly 5 % + IVA de la comisión. Al propietario se le
--     descuenta la comisión de 10 % + su IVA (todas las modalidades, desde la
--     primera reserva), fijada en cada reserva; liquidaciones los martes.
--   · Boletas, facturas y notas de crédito SIMULADAS (tax_documents) y situación
--     tributaria del propietario (tax_status): sube su carpeta tributaria del SII y
--     un administrador la revisa; para publicar amoblado debe tener inicio de
--     actividades y cumplimiento al día.
--   · Cuentas bancarias, devoluciones por transferencia y avalúo fiscal privado.
--   · Reportes de ganancias de Spotly (admin_finance_report) y auditoría
--     encadenada con SHA-256 con búsqueda y verificación de integridad.
-- Se puede ejecutar varias veces; las cuentas con RUT repetido o vacío no lo rompen.
--
-- ATENCIÓN: es destructivo. Borra las tablas y funciones de Spotly en el esquema
-- public. Conserva auth.users (las cuentas), los buckets y los archivos de Storage;
-- los perfiles se recrean desde auth.users. Haz un respaldo antes de ejecutarlo.
--
-- Cómo ejecutarlo: Supabase → SQL Editor → New query → pegar TODO el archivo → Run.
-- Corre en una sola transacción: si algo falla, no se aplica nada.
--
-- Después de ejecutarlo, vuelve a asignar tu cuenta de administrador:
--   UPDATE public.profiles SET role = 'admin' WHERE email = 'TU_CORREO';
-- ==============================================================================

BEGIN;

-- ==============================================================================
-- 1. LIMPIEZA
-- ==============================================================================
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
DROP TRIGGER IF EXISTS on_auth_user_updated ON auth.users;

DROP TABLE IF EXISTS
  public.tax_status, public.tax_documents, public.refund_transfers, public.bank_accounts,
  public.support_tickets, public.user_consents, public.payment_refunds,
  public.owner_payouts, public.space_blocks,
  public.space_views, public.user_reports, public.reviews, public.favorites,
  public.payments, public.wallet_cards, public.discount_codes, public.login_attempts,
  public.kyc_verifications, public.notifications, public.saved_cards,
  public.visit_requests, public.disputes, public.audit_logs, public.contracts,
  public.reservations, public.spaces, public.profiles, public.platform_settings
CASCADE;
DROP SEQUENCE IF EXISTS public.audit_logs_seq;

-- Elimina todas las funciones de public (versiones antiguas incluidas), salvo las
-- que pertenecen a extensiones. CASCADE quita también las políticas de Storage que
-- dependían de ellas; se vuelven a crear más abajo.
DO $$
DECLARE
  f RECORD;
BEGIN
  FOR f IN
    SELECT p.oid::regprocedure AS signature
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('DROP FUNCTION IF EXISTS %s CASCADE', f.signature);
  END LOOP;
END $$;

-- ==============================================================================
-- 2. EXTENSIONES
-- ==============================================================================
-- btree_gist permite la restricción de exclusión anti-sobreventa (texto + rango).
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA extensions;
-- pg_trgm acelera la búsqueda del catálogo por título (ILIKE '%texto%').
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;

-- Ninguna función nueva queda ejecutable por defecto para clientes: los permisos
-- se conceden uno a uno en la sección 10 (mínimo privilegio).
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM anon, authenticated;

-- ==============================================================================
-- 3. FUNCIONES BÁSICAS (no dependen de tablas)
-- ==============================================================================

-- ID legible: spc_xxxx, res_xxxx, etc.
CREATE FUNCTION public.generate_id(prefix TEXT DEFAULT 'id')
RETURNS TEXT
LANGUAGE sql
VOLATILE
SET search_path = public, pg_temp
AS $$
  SELECT prefix || '_' || replace(gen_random_uuid()::text, '-', '');
$$;

CREATE FUNCTION public.normalize_rut(r TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT NULLIF(upper(regexp_replace(COALESCE(r, ''), '[^0-9kK]', '', 'g')), '');
$$;

CREATE FUNCTION public.chile_today()
RETURNS DATE
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT (now() AT TIME ZONE 'America/Santiago')::date;
$$;

-- IP real del cliente, tomada de las cabeceras que PostgREST expone por request.
CREATE FUNCTION public.request_ip()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  headers JSON;
  raw TEXT;
BEGIN
  headers := NULLIF(current_setting('request.headers', true), '')::json;
  IF headers IS NULL THEN
    RETURN NULL;
  END IF;
  raw := COALESCE(headers->>'x-forwarded-for', headers->>'cf-connecting-ip', headers->>'x-real-ip');
  RETURN NULLIF(trim(split_part(COALESCE(raw, ''), ',', 1)), '');
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$;

CREATE FUNCTION public.request_user_agent()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  RETURN left(NULLIF(current_setting('request.headers', true), '')::json->>'user-agent', 500);
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$;

-- Llamadas de confianza: SQL Editor / service role (sin JWT de usuario) o funciones
-- internas que marcan la transacción con spotly.trusted = on. Los roles anon y
-- authenticated nunca son de confianza.
CREATE FUNCTION public.is_trusted_context()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  -- COALESCE: sin rol en la petición el resultado es false, nunca NULL.
  SELECT COALESCE(current_setting('spotly.trusted', true), '') = 'on'
      OR COALESCE(auth.role() = 'service_role', false)
      OR COALESCE(current_setting('role', true), '') = 'service_role'
      OR (
        auth.role() IS NULL
        AND COALESCE(current_setting('role', true), 'none') NOT IN ('anon', 'authenticated')
      );
$$;

-- Entra y sale del modo de confianza restaurando el valor previo, para que una
-- función anidada no apague el modo que activó la función que la llamó.
CREATE FUNCTION public.begin_trusted()
RETURNS TEXT
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev TEXT := COALESCE(current_setting('spotly.trusted', true), '');
BEGIN
  PERFORM set_config('spotly.trusted', 'on', true);
  RETURN v_prev;
END;
$$;

CREATE FUNCTION public.end_trusted(p_prev TEXT)
RETURNS VOID
LANGUAGE sql
SET search_path = public, pg_temp
AS $$
  SELECT set_config('spotly.trusted', CASE WHEN p_prev = 'on' THEN 'on' ELSE 'off' END, true);
$$;

-- Rango ocupado (hora local de Chile). Misma regla que las columnas generadas
-- booking_period / block_period; se usa en disparadores BEFORE, donde las columnas
-- generadas todavía no están calculadas.
CREATE FUNCTION public.period_range(p_start DATE, p_end DATE, p_hour_start INTEGER, p_hour_end INTEGER)
RETURNS tsrange
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE
    WHEN p_hour_start IS NOT NULL AND p_hour_end IS NOT NULL
         AND (p_end > p_start OR p_hour_end > p_hour_start)
    THEN tsrange(p_start + make_interval(hours => p_hour_start),
                 p_end + make_interval(hours => p_hour_end), '[)')
    ELSE tsrange(p_start::timestamp, (p_end + 1)::timestamp, '[)')
  END;
$$;

CREATE FUNCTION public.set_current_timestamp_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- ==============================================================================
-- 4. TABLAS
-- ==============================================================================

-- ---------- profiles: perfiles sincronizados con auth.users ----------
CREATE TABLE public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name TEXT NOT NULL CHECK (length(full_name) <= 200),
  first_names TEXT CHECK (first_names IS NULL OR length(first_names) <= 120),
  surnames TEXT CHECK (surnames IS NULL OR length(surnames) <= 120),
  email TEXT NOT NULL UNIQUE CHECK (length(email) <= 320),
  rut TEXT CHECK (rut IS NULL OR length(rut) <= 15),
  phone TEXT CHECK (phone IS NULL OR length(phone) <= 30),
  avatar_url TEXT CHECK (avatar_url IS NULL OR length(avatar_url) <= 2048),
  gender TEXT CHECK (gender IN ('masculino', 'femenino', 'no_binario', 'otro', 'prefiero_no_decir')),
  birth_date DATE CHECK (birth_date IS NULL OR birth_date <= (CURRENT_DATE - INTERVAL '18 years')::DATE),
  role TEXT NOT NULL DEFAULT 'tenant' CHECK (role IN ('tenant', 'owner', 'admin')),
  owner_terms_accepted BOOLEAN NOT NULL DEFAULT false,
  owner_application_date TIMESTAMPTZ,
  verification_status TEXT NOT NULL DEFAULT 'unverified'
    CHECK (verification_status IN ('unverified', 'in_progress', 'pending_review', 'verified', 'rejected')),
  kyc_rejection_reason TEXT CHECK (kyc_rejection_reason IS NULL OR length(kyc_rejection_reason) <= 1000),
  kyc_data JSONB DEFAULT '{}'::jsonb,
  commune TEXT CHECK (commune IS NULL OR length(commune) <= 100),
  city TEXT CHECK (city IS NULL OR length(city) <= 100),
  is_suspended BOOLEAN NOT NULL DEFAULT false,
  suspended_reason TEXT CHECK (suspended_reason IS NULL OR length(suspended_reason) <= 1000),
  suspended_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.profiles IS 'Perfiles de usuarios sincronizados con auth.users';

-- ---------- spaces: espacios publicados ----------
CREATE TABLE public.spaces (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('spc'),
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  owner_name TEXT NOT NULL CHECK (length(owner_name) <= 200),
  owner_rut TEXT NOT NULL CHECK (length(owner_rut) <= 15),
  owner_verified BOOLEAN NOT NULL DEFAULT false,
  title TEXT NOT NULL CHECK (length(trim(title)) BETWEEN 3 AND 150),
  description TEXT CHECK (description IS NULL OR length(description) <= 10000),
  category TEXT NOT NULL CHECK (category IN (
    'departamento', 'casa', 'cabana', 'oficina', 'cowork', 'sala_reuniones', 'consulta', 'estudio',
    'salon_eventos', 'quincho', 'terreno', 'local_comercial', 'bodega', 'estacionamiento', 'otro')),
  space_environment TEXT NOT NULL DEFAULT 'cerrado' CHECK (space_environment IN ('abierto', 'cerrado')),
  rental_modality TEXT NOT NULL DEFAULT 'por_dia' CHECK (rental_modality IN ('por_hora', 'por_dia', 'mensual', 'abierto')),
  enabled_modalities TEXT[] DEFAULT ARRAY['por_dia']::TEXT[]
    CHECK (enabled_modalities IS NULL OR enabled_modalities <@ ARRAY['por_hora', 'por_dia', 'mensual', 'abierto']::TEXT[]),
  price_unit TEXT DEFAULT 'day' CHECK (price_unit IN ('hour', 'day', 'month')),
  commune TEXT NOT NULL CHECK (length(commune) <= 100),
  region TEXT NOT NULL CHECK (length(region) <= 100),
  address TEXT NOT NULL CHECK (length(address) <= 300),
  price_per_day NUMERIC(12,0) NOT NULL CHECK (price_per_day >= 0),
  price_per_hour NUMERIC(12,0) CHECK (price_per_hour IS NULL OR price_per_hour >= 0),
  price_per_month NUMERIC(12,0) CHECK (price_per_month IS NULL OR price_per_month >= 0),
  capacity INTEGER NOT NULL DEFAULT 1 CHECK (capacity BETWEEN 0 AND 100000),
  surface_m2 NUMERIC NOT NULL DEFAULT 1 CHECK (surface_m2 > 0 AND surface_m2 <= 1000000),
  amenities TEXT[] DEFAULT '{}'::TEXT[] CHECK (amenities IS NULL OR cardinality(amenities) <= 60),
  rules TEXT[] DEFAULT '{}'::TEXT[] CHECK (rules IS NULL OR cardinality(rules) <= 60),
  opening_hours TEXT CHECK (opening_hours IS NULL OR length(opening_hours) <= 200),
  security_deposit NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (security_deposit >= 0),
  images TEXT[] DEFAULT '{}'::TEXT[] CHECK (images IS NULL OR cardinality(images) <= 20),
  is_verified BOOLEAN NOT NULL DEFAULT false,
  status TEXT NOT NULL DEFAULT 'pending_approval' CHECK (status IN ('active', 'pending_approval', 'paused', 'deleted')),
  rating NUMERIC(2,1) NOT NULL DEFAULT 0 CHECK (rating BETWEEN 0 AND 5),
  reviews_count INTEGER NOT NULL DEFAULT 0 CHECK (reviews_count >= 0),
  min_booking_days INTEGER DEFAULT 1 CHECK (min_booking_days IS NULL OR min_booking_days >= 1),
  min_booking_hours INTEGER DEFAULT 1 CHECK (min_booking_hours IS NULL OR min_booking_hours BETWEEN 1 AND 24),
  instant_booking BOOLEAN DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.spaces IS 'Espacios publicados: departamentos, oficinas, salones, quinchos y otros recintos';

-- ---------- discount_codes: códigos de descuento (RF-21) ----------
CREATE TABLE public.discount_codes (
  code TEXT PRIMARY KEY CHECK (code = upper(code) AND length(code) BETWEEN 3 AND 30),
  description TEXT CHECK (description IS NULL OR length(description) <= 300),
  percent_off INTEGER NOT NULL CHECK (percent_off BETWEEN 1 AND 100),
  max_discount_clp NUMERIC(12,0) CHECK (max_discount_clp IS NULL OR max_discount_clp > 0),
  valid_from DATE,
  valid_until DATE,
  max_uses INTEGER CHECK (max_uses IS NULL OR max_uses > 0),
  used_count INTEGER NOT NULL DEFAULT 0 CHECK (used_count >= 0),
  active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT discount_codes_usage_limit CHECK (max_uses IS NULL OR used_count <= max_uses),
  CONSTRAINT discount_codes_dates CHECK (valid_from IS NULL OR valid_until IS NULL OR valid_until >= valid_from)
);

-- ---------- reservations: reservas (RF-15 a RF-18) ----------
CREATE TABLE public.reservations (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('res'),
  -- RESTRICT: una reserva es un registro financiero y legal; no se borra en cascada
  -- al eliminar el espacio o la cuenta (el espacio se pausa, la cuenta se anonimiza).
  space_id TEXT NOT NULL REFERENCES public.spaces(id) ON DELETE RESTRICT,
  space_title TEXT NOT NULL,
  space_address TEXT,
  space_image TEXT,
  space_category TEXT,
  space_environment TEXT,
  tenant_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  tenant_name TEXT NOT NULL CHECK (length(tenant_name) <= 200),
  tenant_email TEXT NOT NULL CHECK (length(tenant_email) <= 320),
  tenant_phone TEXT CHECK (tenant_phone IS NULL OR length(tenant_phone) <= 30),
  tenant_rut TEXT NOT NULL CHECK (length(tenant_rut) <= 15),
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  owner_name TEXT NOT NULL,
  owner_rut TEXT,
  start_date DATE NOT NULL,
  end_date DATE NOT NULL,
  total_days INTEGER NOT NULL CHECK (total_days >= 0),
  daily_rate_clp NUMERIC(12,0) NOT NULL CHECK (daily_rate_clp >= 0),
  rental_modality TEXT DEFAULT 'por_dia' CHECK (rental_modality IS NULL OR rental_modality IN ('por_hora', 'por_dia', 'mensual', 'abierto')),
  duration_units NUMERIC CHECK (duration_units IS NULL OR duration_units >= 0),
  price_unit TEXT DEFAULT 'day' CHECK (price_unit IS NULL OR price_unit IN ('hour', 'day', 'month')),
  hour_start INTEGER CHECK (hour_start IS NULL OR hour_start BETWEEN 0 AND 23),
  hour_end INTEGER CHECK (hour_end IS NULL OR hour_end BETWEEN 1 AND 24),
  time_slot_string TEXT CHECK (time_slot_string IS NULL OR length(time_slot_string) <= 100),
  rental_month TEXT CHECK (rental_month IS NULL OR length(rental_month) <= 50),
  subtotal_clp NUMERIC(12,0) NOT NULL CHECK (subtotal_clp >= 0),
  platform_fee_clp NUMERIC(12,0) NOT NULL CHECK (platform_fee_clp >= 0),
  security_deposit_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (security_deposit_clp >= 0),
  discount_code TEXT REFERENCES public.discount_codes(code) ON UPDATE CASCADE ON DELETE SET NULL,
  discount_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (discount_clp >= 0),
  total_clp NUMERIC(12,0) NOT NULL CHECK (total_clp >= 0),
  intended_use TEXT NOT NULL CHECK (length(intended_use) <= 2000),
  payment_simulation JSONB,
  status TEXT NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'confirmed', 'cancelled', 'rejected', 'completed')),
  payment_status TEXT NOT NULL DEFAULT 'pending'
    CHECK (payment_status IN ('pending', 'paid', 'failed', 'refund_pending', 'refunded',
                              'partially_refunded', 'not_required', 'legacy_simulated')),
  refund_amount_clp NUMERIC(12,0) CHECK (refund_amount_clp IS NULL OR refund_amount_clp >= 0),
  digital_contract_id TEXT,
  dispute_status TEXT DEFAULT 'none'
    CHECK (dispute_status IN ('none', 'opened', 'in_review', 'resolved')),
  dispute_reason TEXT CHECK (dispute_reason IS NULL OR length(dispute_reason) <= 4000),
  cancelled_at TIMESTAMPTZ,
  cancelled_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  cancellation_reason TEXT CHECK (cancellation_reason IS NULL OR length(cancellation_reason) <= 1000),
  confirmed_at TIMESTAMPTZ,
  paid_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- Período ocupado como rango de tiempo (hora local de Chile, sin zona).
  booking_period tsrange GENERATED ALWAYS AS (
    CASE
      WHEN hour_start IS NOT NULL AND hour_end IS NOT NULL
           AND (end_date > start_date OR hour_end > hour_start)
      THEN tsrange(start_date + make_interval(hours => hour_start),
                   end_date + make_interval(hours => hour_end), '[)')
      ELSE tsrange(start_date::timestamp, (end_date + 1)::timestamp, '[)')
    END
  ) STORED,
  CONSTRAINT reservations_dates_check CHECK (end_date >= start_date),
  CONSTRAINT reservations_hours_check CHECK (
    hour_start IS NULL OR hour_end IS NULL OR end_date > start_date OR hour_end > hour_start),
  -- Anti-sobreventa (RF-16, RNF-03): el motor rechaza dos reservas activas que se solapen.
  CONSTRAINT reservations_no_overlap EXCLUDE USING gist (space_id WITH =, booking_period WITH &&)
    WHERE (status IN ('pending', 'confirmed'))
);
COMMENT ON TABLE public.reservations IS 'Reservas de espacios con pago, garantía y estado';

-- ---------- contracts: contratos digitales (RF-24, RF-26) ----------
CREATE TABLE public.contracts (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('ctr'),
  -- Un contrato por reserva; no se borra junto con la reserva.
  reservation_id TEXT NOT NULL UNIQUE REFERENCES public.reservations(id) ON DELETE RESTRICT,
  space_title TEXT NOT NULL,
  space_address TEXT NOT NULL,
  tenant_name TEXT NOT NULL,
  tenant_rut TEXT NOT NULL,
  owner_name TEXT NOT NULL,
  owner_rut TEXT NOT NULL,
  total_clp NUMERIC(12,0) NOT NULL CHECK (total_clp >= 0),
  guarantee_deposit_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (guarantee_deposit_clp >= 0),
  start_date DATE NOT NULL,
  end_date DATE NOT NULL,
  clauses TEXT[] NOT NULL DEFAULT '{}'::TEXT[] CHECK (cardinality(clauses) <= 100),
  signed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  contract_hash TEXT NOT NULL CHECK (length(contract_hash) <= 200),
  hash_algorithm TEXT NOT NULL DEFAULT 'legacy' CHECK (length(hash_algorithm) <= 30),
  hash_version TEXT CHECK (hash_version IS NULL OR length(hash_version) <= 30),
  signer_ip TEXT CHECK (signer_ip IS NULL OR length(signer_ip) <= 100),
  price_unit TEXT,
  rental_modality TEXT,
  signature_image TEXT,
  signature_type TEXT DEFAULT 'digital_canvas',
  tenant_signature JSONB,
  pdf_url TEXT CHECK (pdf_url IS NULL OR length(pdf_url) <= 2048),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.contracts IS 'Contratos digitales firmados, inmutables, con resumen SHA-256';

-- ---------- audit_logs: bitácora de solo adición (RF-33, RNF-14) ----------
-- user_id no es llave foránea a propósito: la bitácora se conserva aunque se
-- elimine el usuario y también registra eventos anónimos o del sistema.
CREATE TABLE public.audit_logs (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('aud'),
  action TEXT NOT NULL CHECK (length(action) <= 100),
  user_id TEXT NOT NULL,
  user_email TEXT NOT NULL,
  user_role TEXT NOT NULL,
  ip TEXT,
  user_agent TEXT,
  timestamp TIMESTAMPTZ NOT NULL DEFAULT now(),
  severity TEXT NOT NULL CHECK (severity IN ('info', 'warning', 'security', 'critical')),
  details JSONB NOT NULL DEFAULT '{}'::jsonb
);
COMMENT ON TABLE public.audit_logs IS 'Bitácora inmutable de auditoría y seguridad';

-- ---------- disputes: reclamos y mediación ----------
CREATE TABLE public.disputes (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('dsp'),
  reservation_id TEXT REFERENCES public.reservations(id) ON DELETE SET NULL,
  space_id TEXT REFERENCES public.spaces(id) ON DELETE SET NULL,
  space_title TEXT NOT NULL,
  tenant_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  owner_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  -- Quién abrió el reclamo: el arrendatario o el propietario de la reserva.
  opened_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  tenant_name TEXT NOT NULL,
  tenant_rut TEXT NOT NULL,
  owner_name TEXT NOT NULL,
  owner_rut TEXT NOT NULL,
  amount_clp NUMERIC(12,0) NOT NULL CHECK (amount_clp >= 0),
  subtotal_clp NUMERIC(12,0),
  security_deposit_clp NUMERIC(12,0),
  platform_fee_clp NUMERIC(12,0),
  problem_category TEXT CHECK (problem_category IS NULL OR length(problem_category) <= 100),
  reason TEXT NOT NULL CHECK (length(reason) <= 4000),
  status TEXT NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'investigating', 'resolved_refund', 'resolved_owner')),
  resolution_notes TEXT CHECK (resolution_notes IS NULL OR length(resolution_notes) <= 4000),
  resolved_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.disputes IS 'Reclamos y disputas entre arrendatarios y propietarios';

-- ---------- visit_requests: visitas presenciales o virtuales ----------
CREATE TABLE public.visit_requests (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('vis'),
  space_id TEXT NOT NULL REFERENCES public.spaces(id) ON DELETE CASCADE,
  space_title TEXT NOT NULL,
  space_address TEXT,
  space_image TEXT,
  tenant_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  tenant_name TEXT NOT NULL,
  tenant_email TEXT NOT NULL,
  tenant_phone TEXT NOT NULL CHECK (length(tenant_phone) <= 30),
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  owner_name TEXT NOT NULL,
  owner_rut TEXT,
  visit_date DATE NOT NULL,
  visit_time_slot TEXT NOT NULL CHECK (length(visit_time_slot) <= 50),
  modality TEXT NOT NULL DEFAULT 'presencial' CHECK (modality IN ('presencial', 'virtual')),
  attendees_count INTEGER NOT NULL DEFAULT 1 CHECK (attendees_count BETWEEN 1 AND 50),
  notes TEXT CHECK (notes IS NULL OR length(notes) <= 2000),
  status TEXT NOT NULL DEFAULT 'confirmed'
    CHECK (status IN ('pending', 'confirmed', 'completed', 'cancelled')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.visit_requests IS 'Agendamiento de visitas a los espacios';

-- ---------- notifications: avisos persistentes (RF-34) ----------
CREATE TABLE public.notifications (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('ntf'),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  title TEXT NOT NULL CHECK (length(title) <= 200),
  message TEXT NOT NULL CHECK (length(message) <= 4000),
  type TEXT NOT NULL DEFAULT 'info' CHECK (type IN ('info', 'success', 'warning', 'error')),
  link TEXT CHECK (link IS NULL OR length(link) <= 500),
  read BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------- kyc_verifications: historial de verificación (RF-30/31) ----------
CREATE TABLE public.kyc_verifications (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('kyc'),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status TEXT NOT NULL DEFAULT 'pending_review' CHECK (status IN ('pending_review', 'verified', 'rejected')),
  submitted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  resolved_at TIMESTAMPTZ,
  resolved_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  rejection_reason TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------- login_attempts: bloqueo por intentos fallidos (RNF-04) ----------
-- Sin llave foránea a propósito: registra intentos sobre correos que pueden no
-- existir. El contador es por (correo, IP) y hay un límite global por IP
-- (email = '*'). Solo lo usa el backend (service_role) desde /api/auth.
CREATE TABLE public.login_attempts (
  email TEXT NOT NULL,
  ip TEXT NOT NULL,
  failed_count INTEGER NOT NULL DEFAULT 0,
  first_failed_at TIMESTAMPTZ,
  locked_until TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (email, ip)
);

-- ---------- wallet_cards: billetera con Transbank Oneclick Mall ----------
-- Spotly no guarda números de tarjeta: Transbank entrega un identificador
-- (tbk_user) que solo lee el backend; el cliente ve el tipo y los últimos 4 dígitos.
CREATE TABLE public.wallet_cards (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('crd'),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'active', 'failed')),
  environment TEXT NOT NULL DEFAULT 'integration' CHECK (environment IN ('integration', 'production')),
  inscription_token TEXT UNIQUE,
  tbk_user TEXT,
  card_type TEXT CHECK (card_type IS NULL OR length(card_type) <= 30),
  card_last4 TEXT CHECK (card_last4 IS NULL OR card_last4 ~ '^[0-9]{4}$'),
  is_default BOOLEAN NOT NULL DEFAULT false,
  return_path TEXT CHECK (return_path IS NULL OR length(return_path) <= 500),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------- payments: pagos Webpay Plus y Oneclick (RF-17) ----------
CREATE TABLE public.payments (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('pay'),
  reservation_id TEXT NOT NULL REFERENCES public.reservations(id) ON DELETE RESTRICT,
  tenant_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  provider TEXT NOT NULL DEFAULT 'webpay_plus' CHECK (provider IN ('webpay_plus', 'oneclick_mall')),
  environment TEXT NOT NULL DEFAULT 'integration' CHECK (environment IN ('integration', 'production')),
  buy_order TEXT NOT NULL UNIQUE,
  session_id TEXT NOT NULL,
  token TEXT UNIQUE,
  amount_clp NUMERIC(12,0) NOT NULL CHECK (amount_clp > 0),
  status TEXT NOT NULL DEFAULT 'created'
    CHECK (status IN ('created', 'authorized', 'failed', 'aborted', 'refunded', 'partially_refunded')),
  response_code INTEGER,
  authorization_code TEXT,
  card_last4 TEXT CHECK (card_last4 IS NULL OR card_last4 ~ '^[0-9]{4}$'),
  payment_type_code TEXT,
  installments_number INTEGER,
  transaction_date TIMESTAMPTZ,
  raw_response JSONB,
  refunded_amount_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (refunded_amount_clp >= 0),
  refund_response JSONB,
  wallet_card_id TEXT REFERENCES public.wallet_cards(id) ON DELETE SET NULL,
  child_commerce_code TEXT,
  child_buy_order TEXT,
  committed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT payments_refund_not_above_amount CHECK (refunded_amount_clp <= amount_clp)
);

-- ---------- favorites (RF-13) ----------
CREATE TABLE public.favorites (
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  space_id TEXT NOT NULL REFERENCES public.spaces(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, space_id)
);

-- ---------- reviews: valoraciones (RF-29, KPI-08) ----------
CREATE TABLE public.reviews (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('rev'),
  space_id TEXT NOT NULL REFERENCES public.spaces(id) ON DELETE CASCADE,
  reservation_id TEXT NOT NULL UNIQUE REFERENCES public.reservations(id) ON DELETE CASCADE,
  tenant_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  tenant_name TEXT NOT NULL,
  rating SMALLINT NOT NULL CHECK (rating BETWEEN 1 AND 5),
  comment TEXT CHECK (comment IS NULL OR length(comment) <= 1000),
  owner_reply TEXT CHECK (owner_reply IS NULL OR length(owner_reply) <= 1000),
  owner_replied_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------- user_reports: reportes de publicaciones y usuarios (RF-32) ----------
CREATE TABLE public.user_reports (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('rpt'),
  reporter_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reporter_email TEXT,
  target_type TEXT NOT NULL CHECK (target_type IN ('space', 'user')),
  target_space_id TEXT REFERENCES public.spaces(id) ON DELETE SET NULL,
  target_user_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  target_label TEXT NOT NULL CHECK (length(target_label) <= 300),
  category TEXT NOT NULL CHECK (length(category) <= 100),
  description TEXT NOT NULL CHECK (length(description) BETWEEN 10 AND 2000),
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'reviewing', 'resolved', 'dismissed')),
  admin_notes TEXT CHECK (admin_notes IS NULL OR length(admin_notes) <= 2000),
  resolved_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  resolved_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT user_reports_target_check CHECK (
    (target_type = 'space' AND target_space_id IS NOT NULL) OR
    (target_type = 'user' AND target_user_id IS NOT NULL)
  )
);

-- ---------- space_views: visitas al detalle (KPI-04) ----------
CREATE TABLE public.space_views (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  space_id TEXT NOT NULL REFERENCES public.spaces(id) ON DELETE CASCADE,
  viewer_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  -- Clave de deduplicación (usuario o hash de IP) que fija el disparador.
  viewer_key TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------- space_blocks: fechas bloqueadas por el propietario (RF-14) ----------
-- Mantención, uso propio, etc. Bloquean el calendario igual que una reserva.
CREATE TABLE public.space_blocks (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('blk'),
  space_id TEXT NOT NULL REFERENCES public.spaces(id) ON DELETE CASCADE,
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  start_date DATE NOT NULL,
  end_date DATE NOT NULL,
  hour_start INTEGER CHECK (hour_start IS NULL OR hour_start BETWEEN 0 AND 23),
  hour_end INTEGER CHECK (hour_end IS NULL OR hour_end BETWEEN 1 AND 24),
  reason TEXT CHECK (reason IS NULL OR length(reason) <= 300),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  block_period tsrange GENERATED ALWAYS AS (
    CASE
      WHEN hour_start IS NOT NULL AND hour_end IS NOT NULL
           AND (end_date > start_date OR hour_end > hour_start)
      THEN tsrange(start_date + make_interval(hours => hour_start),
                   end_date + make_interval(hours => hour_end), '[)')
      ELSE tsrange(start_date::timestamp, (end_date + 1)::timestamp, '[)')
    END
  ) STORED,
  CONSTRAINT space_blocks_dates_check CHECK (end_date >= start_date),
  CONSTRAINT space_blocks_hours_check CHECK (
    hour_start IS NULL OR hour_end IS NULL OR end_date > start_date OR hour_end > hour_start)
);
COMMENT ON TABLE public.space_blocks IS 'Períodos en que el propietario bloquea su espacio';

-- ---------- owner_payouts: liquidaciones al propietario ----------
-- Se generan al finalizar la reserva: el propietario recibe el arriendo menos el
-- descuento (la comisión queda en Spotly; la garantía vuelve al arrendatario).
CREATE TABLE public.owner_payouts (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('pyo'),
  reservation_id TEXT NOT NULL UNIQUE REFERENCES public.reservations(id) ON DELETE RESTRICT,
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  gross_clp NUMERIC(12,0) NOT NULL CHECK (gross_clp >= 0),
  platform_fee_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (platform_fee_clp >= 0),
  discount_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (discount_clp >= 0),
  amount_clp NUMERIC(12,0) NOT NULL CHECK (amount_clp >= 0),
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'paid', 'on_hold', 'cancelled')),
  transfer_reference TEXT CHECK (transfer_reference IS NULL OR length(transfer_reference) <= 200),
  paid_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.owner_payouts IS 'Liquidaciones de arriendos pagadas a propietarios';

-- ---------- payment_refunds: reembolsos (uno o varios por pago) ----------
CREATE TABLE public.payment_refunds (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('rfd'),
  payment_id TEXT NOT NULL REFERENCES public.payments(id) ON DELETE RESTRICT,
  reservation_id TEXT NOT NULL REFERENCES public.reservations(id) ON DELETE RESTRICT,
  amount_clp NUMERIC(12,0) NOT NULL CHECK (amount_clp > 0),
  status TEXT NOT NULL DEFAULT 'requested' CHECK (status IN ('requested', 'succeeded', 'failed')),
  reason TEXT CHECK (reason IS NULL OR length(reason) <= 500),
  provider_response JSONB,
  requested_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.payment_refunds IS 'Reembolsos de Transbank; los escribe solo el backend';

-- ---------- user_consents: registro de consentimientos (Ley 19.628 / 21.719) ----------
CREATE TABLE public.user_consents (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('cns'),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  document TEXT NOT NULL CHECK (document IN ('terms', 'privacy', 'owner_terms', 'kyc', 'cookies')),
  version TEXT NOT NULL CHECK (length(version) BETWEEN 1 AND 30),
  accepted BOOLEAN NOT NULL DEFAULT true,
  ip TEXT,
  user_agent TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.user_consents IS 'Historial inmutable de aceptación de términos y privacidad';

-- ---------- support_tickets: mesa de ayuda ----------
-- Cualquier persona puede escribir (con o sin cuenta) mediante submit_support_ticket().
-- Sin cuenta, user_id queda NULL y se responde al correo de contacto.
CREATE TABLE public.support_tickets (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('tkt'),
  user_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  reservation_id TEXT REFERENCES public.reservations(id) ON DELETE SET NULL,
  topic TEXT NOT NULL DEFAULT 'general'
    CHECK (topic IN ('general', 'account', 'payments', 'technical', 'privacy_access', 'privacy_delete', 'other')),
  contact_name TEXT NOT NULL CHECK (length(trim(contact_name)) BETWEEN 2 AND 120),
  contact_email TEXT NOT NULL CHECK (length(contact_email) <= 254 AND contact_email ~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
  client_ip TEXT CHECK (client_ip IS NULL OR length(client_ip) <= 64),
  subject TEXT NOT NULL CHECK (length(trim(subject)) BETWEEN 3 AND 200),
  message TEXT NOT NULL CHECK (length(message) BETWEEN 10 AND 4000),
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'in_progress', 'resolved', 'closed')),
  admin_reply TEXT CHECK (admin_reply IS NULL OR length(admin_reply) <= 4000),
  replied_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  replied_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.support_tickets IS 'Solicitudes de soporte de usuarios';

-- IVA del arriendo (19 %) cuando el espacio es amoblado o equipado. Va incluido en
-- subtotal_clp (subtotal = arriendo neto + IVA del arriendo); lo declara el propietario.
ALTER TABLE public.reservations
  ADD COLUMN IF NOT EXISTS rent_iva_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (rent_iva_clp >= 0);

-- La reserva apunta a su contrato (lo fija el disparador de contratos).
ALTER TABLE public.reservations
  ADD CONSTRAINT reservations_digital_contract_fk
  FOREIGN KEY (digital_contract_id) REFERENCES public.contracts(id) ON DELETE SET NULL;

-- ==============================================================================
-- 5. ÍNDICES Y UNICIDAD (sin índices redundantes)
-- ==============================================================================
-- Unicidad de negocio: evita registros duplicados.
CREATE UNIQUE INDEX profiles_rut_unique ON public.profiles (public.normalize_rut(rut))
  WHERE public.normalize_rut(rut) IS NOT NULL;
CREATE UNIQUE INDEX spaces_owner_title_address_unique
  ON public.spaces (owner_id, lower(trim(title)), lower(trim(address)));
CREATE UNIQUE INDEX visit_requests_no_duplicates
  ON public.visit_requests (tenant_id, space_id, visit_date, visit_time_slot)
  WHERE status IN ('pending', 'confirmed');
CREATE UNIQUE INDEX payments_one_authorized_per_reservation
  ON public.payments (reservation_id) WHERE status IN ('authorized', 'refunded', 'partially_refunded');
CREATE UNIQUE INDEX wallet_cards_one_default
  ON public.wallet_cards (user_id) WHERE is_default AND status = 'active';
CREATE UNIQUE INDEX wallet_cards_no_duplicate_active
  ON public.wallet_cards (user_id, card_type, card_last4) WHERE status = 'active';

-- Catálogo público y paneles.
CREATE INDEX idx_spaces_owner ON public.spaces (owner_id);
CREATE INDEX idx_spaces_active_recent ON public.spaces (created_at DESC) WHERE status = 'active';
CREATE INDEX idx_spaces_status_commune_category ON public.spaces (status, commune, category);
CREATE INDEX idx_spaces_title_trgm ON public.spaces USING gin (title extensions.gin_trgm_ops);

CREATE INDEX idx_reservations_tenant_recent ON public.reservations (tenant_id, created_at DESC);
CREATE INDEX idx_reservations_owner_recent ON public.reservations (owner_id, created_at DESC);
CREATE INDEX idx_reservations_space_status ON public.reservations (space_id, status);
CREATE INDEX idx_reservations_dates ON public.reservations (start_date, end_date);
CREATE INDEX idx_reservations_contract ON public.reservations (digital_contract_id) WHERE digital_contract_id IS NOT NULL;
CREATE INDEX idx_reservations_discount_code ON public.reservations (discount_code) WHERE discount_code IS NOT NULL;
CREATE INDEX idx_reservations_cancelled_by ON public.reservations (cancelled_by) WHERE cancelled_by IS NOT NULL;
CREATE INDEX idx_reservations_pending_payment
  ON public.reservations (space_id, created_at) WHERE status = 'pending' AND payment_status = 'pending';

CREATE INDEX idx_contracts_signed_at ON public.contracts (signed_at DESC);

CREATE INDEX idx_audit_logs_user ON public.audit_logs (user_id);
CREATE INDEX idx_audit_logs_timestamp ON public.audit_logs (timestamp DESC);
CREATE INDEX idx_audit_logs_action ON public.audit_logs (action);
CREATE INDEX idx_audit_logs_severity_time ON public.audit_logs (severity, timestamp DESC);

CREATE INDEX idx_disputes_reservation ON public.disputes (reservation_id);
CREATE INDEX idx_disputes_space ON public.disputes (space_id);
CREATE INDEX idx_disputes_tenant ON public.disputes (tenant_id);
CREATE INDEX idx_disputes_owner ON public.disputes (owner_id);
CREATE INDEX idx_disputes_status ON public.disputes (status);

CREATE INDEX idx_visit_requests_space_status ON public.visit_requests (space_id, tenant_id, status);
CREATE INDEX idx_visit_requests_tenant ON public.visit_requests (tenant_id);
CREATE INDEX idx_visit_requests_owner ON public.visit_requests (owner_id);
CREATE INDEX idx_visit_requests_date ON public.visit_requests (visit_date);

CREATE INDEX idx_notifications_user ON public.notifications (user_id, created_at DESC);
CREATE INDEX idx_notifications_unread ON public.notifications (user_id) WHERE NOT read;

CREATE INDEX idx_kyc_verifications_user ON public.kyc_verifications (user_id, submitted_at DESC);
CREATE INDEX idx_kyc_verifications_resolved ON public.kyc_verifications (resolved_at) WHERE resolved_at IS NOT NULL;
CREATE INDEX idx_kyc_verifications_resolved_by ON public.kyc_verifications (resolved_by) WHERE resolved_by IS NOT NULL;

CREATE INDEX idx_login_attempts_updated ON public.login_attempts (updated_at);

CREATE INDEX idx_wallet_cards_user ON public.wallet_cards (user_id, created_at DESC);

CREATE INDEX idx_payments_reservation ON public.payments (reservation_id);
CREATE INDEX idx_payments_tenant ON public.payments (tenant_id, created_at DESC);
CREATE INDEX idx_payments_wallet_card ON public.payments (wallet_card_id) WHERE wallet_card_id IS NOT NULL;

CREATE INDEX idx_favorites_space ON public.favorites (space_id);

CREATE INDEX idx_reviews_space ON public.reviews (space_id, created_at DESC);
CREATE INDEX idx_reviews_tenant ON public.reviews (tenant_id);

CREATE INDEX idx_user_reports_status ON public.user_reports (status, created_at DESC);
CREATE INDEX idx_user_reports_reporter ON public.user_reports (reporter_id);
CREATE INDEX idx_user_reports_target_space ON public.user_reports (target_space_id) WHERE target_space_id IS NOT NULL;
CREATE INDEX idx_user_reports_target_user ON public.user_reports (target_user_id) WHERE target_user_id IS NOT NULL;
CREATE INDEX idx_user_reports_resolved_by ON public.user_reports (resolved_by) WHERE resolved_by IS NOT NULL;

CREATE INDEX idx_space_views_space ON public.space_views (space_id, created_at DESC);
CREATE INDEX idx_space_views_created ON public.space_views (created_at DESC);
CREATE INDEX idx_space_views_viewer ON public.space_views (viewer_id) WHERE viewer_id IS NOT NULL;
CREATE INDEX idx_space_views_dedupe ON public.space_views (space_id, viewer_key, created_at DESC);

CREATE INDEX idx_space_blocks_space ON public.space_blocks USING gist (space_id, block_period);
CREATE INDEX idx_space_blocks_owner ON public.space_blocks (owner_id);

CREATE INDEX idx_owner_payouts_owner ON public.owner_payouts (owner_id, created_at DESC);
CREATE INDEX idx_owner_payouts_pending ON public.owner_payouts (created_at) WHERE status = 'pending';

CREATE INDEX idx_payment_refunds_payment ON public.payment_refunds (payment_id);
CREATE INDEX idx_payment_refunds_reservation ON public.payment_refunds (reservation_id);
CREATE INDEX idx_payment_refunds_requested_by ON public.payment_refunds (requested_by) WHERE requested_by IS NOT NULL;

CREATE INDEX idx_user_consents_user ON public.user_consents (user_id, document, created_at DESC);

CREATE INDEX idx_support_tickets_user ON public.support_tickets (user_id, created_at DESC);
CREATE INDEX idx_support_tickets_status ON public.support_tickets (status, created_at DESC);
CREATE INDEX idx_support_tickets_reservation ON public.support_tickets (reservation_id) WHERE reservation_id IS NOT NULL;
CREATE INDEX idx_support_tickets_replied_by ON public.support_tickets (replied_by) WHERE replied_by IS NOT NULL;

-- ==============================================================================
-- 6. FUNCIONES DE NEGOCIO Y SEGURIDAD
-- ==============================================================================
-- Todas fijan search_path (evita secuestro de objetos) y ninguna arma SQL
-- dinámico con datos del usuario: los valores se pasan siempre como parámetros,
-- por lo que no hay vía de inyección SQL.

-- ---------- Roles ----------
CREATE FUNCTION public.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = auth.uid() AND role = 'admin'
  );
$$;

-- ---------- Auditoría (RF-33, RNF-08, RNF-14) ----------
CREATE FUNCTION public.write_audit(
  p_action TEXT,
  p_severity TEXT,
  p_user_id TEXT,
  p_details JSONB,
  p_ip TEXT DEFAULT NULL,
  p_user_agent TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_email TEXT;
  v_role TEXT;
BEGIN
  SELECT email, role INTO v_email, v_role FROM public.profiles WHERE id::text = p_user_id;
  INSERT INTO public.audit_logs (action, user_id, user_email, user_role, severity, details, ip, user_agent)
  VALUES (
    left(p_action, 100),
    COALESCE(p_user_id, 'system'),
    COALESCE(v_email, 'sistema@spotly.cl'),
    COALESCE(v_role, 'system'),
    p_severity,
    COALESCE(p_details, '{}'::jsonb),
    left(p_ip, 100),
    left(p_user_agent, 500)
  );
END;
$$;

CREATE FUNCTION public.audit_logs_before_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  -- La fecha la fija la base. La IP la informa el backend (p_ip de write_audit)
  -- o se toma de las cabeceras del request que originó el evento.
  NEW.ip := COALESCE(NEW.ip, public.request_ip(), 'no disponible');
  NEW.user_agent := COALESCE(NEW.user_agent, public.request_user_agent());
  NEW.timestamp := now();
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.audit_logs_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'audit_logs es una bitácora de solo adición: no admite %', TG_OP;
END;
$$;

-- ---------- Notificaciones (RF-34) ----------
CREATE FUNCTION public.notify_user(
  p_user_id UUID,
  p_title TEXT,
  p_message TEXT,
  p_type TEXT DEFAULT 'info',
  p_link TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_user_id IS NULL THEN
    RETURN;
  END IF;
  INSERT INTO public.notifications (user_id, title, message, type, link)
  VALUES (p_user_id, left(p_title, 200), left(p_message, 4000), p_type, left(p_link, 500));
END;
$$;

-- ---------- Alta y sincronización de perfiles desde Supabase Auth ----------
CREATE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  profile_role TEXT;
  v_birth DATE;
BEGIN
  -- El registro público solo crea arrendatarios o propietarios, nunca administradores.
  profile_role := CASE WHEN NEW.raw_user_meta_data->>'role' = 'owner' THEN 'owner' ELSE 'tenant' END;

  BEGIN
    v_birth := NULLIF(NEW.raw_user_meta_data->>'birth_date', '')::DATE;
  EXCEPTION WHEN OTHERS THEN
    v_birth := NULL;
  END;

  INSERT INTO public.profiles (
    id, full_name, first_names, surnames, email, rut, phone, gender, birth_date,
    role, owner_terms_accepted, verification_status, created_at, updated_at
  )
  VALUES (
    NEW.id,
    left(COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.raw_user_meta_data->>'name', 'Usuario Spotly'), 200),
    left(COALESCE(NEW.raw_user_meta_data->>'first_names', ''), 120),
    left(COALESCE(NEW.raw_user_meta_data->>'surnames', ''), 120),
    NEW.email,
    left(COALESCE(NEW.raw_user_meta_data->>'rut', ''), 15),
    left(COALESCE(NEW.raw_user_meta_data->>'phone', ''), 30),
    CASE WHEN NEW.raw_user_meta_data->>'gender' IN ('masculino', 'femenino', 'no_binario', 'otro', 'prefiero_no_decir')
         THEN NEW.raw_user_meta_data->>'gender' ELSE 'prefiero_no_decir' END,
    v_birth,
    profile_role,
    COALESCE((NEW.raw_user_meta_data->>'owner_terms_accepted')::boolean, false),
    'unverified',
    now(),
    now()
  )
  -- raw_user_meta_data lo controla el usuario (auth.updateUser) y esta ruta corre
  -- sin JWT, así que no pasa por guard_profile_privileged_fields: con la identidad
  -- verificada, nombre, RUT y fecha de nacimiento quedan bloqueados.
  ON CONFLICT (id) DO UPDATE SET
    full_name = CASE WHEN profiles.verification_status = 'verified' THEN profiles.full_name ELSE EXCLUDED.full_name END,
    first_names = CASE WHEN profiles.verification_status = 'verified' THEN profiles.first_names ELSE EXCLUDED.first_names END,
    surnames = CASE WHEN profiles.verification_status = 'verified' THEN profiles.surnames ELSE EXCLUDED.surnames END,
    email = EXCLUDED.email,
    rut = CASE WHEN profiles.verification_status = 'verified' THEN profiles.rut ELSE EXCLUDED.rut END,
    phone = EXCLUDED.phone,
    gender = EXCLUDED.gender,
    birth_date = CASE WHEN profiles.verification_status = 'verified' THEN profiles.birth_date ELSE EXCLUDED.birth_date END,
    updated_at = now();

  IF TG_OP = 'INSERT' THEN
    PERFORM public.write_audit('USER_REGISTERED_SUPABASE', 'security', NEW.id::text,
      jsonb_build_object('ownerTermsAccepted', COALESCE((NEW.raw_user_meta_data->>'owner_terms_accepted')::boolean, false)));
  END IF;

  RETURN NEW;
END;
$$;

-- ---------- Disponibilidad de correo y RUT antes del registro ----------
-- Supabase Auth, con la confirmación de correo activa, responde "éxito" al
-- registrar un correo que ya existe (no revela si la cuenta existe) y el
-- formulario mostraba "Cuenta creada". Esta función permite avisar antes de
-- llamar a signUp. Solo devuelve dos booleanos, nunca datos de la cuenta.
-- El índice único profiles_rut_unique y el UNIQUE de auth.users siguen siendo
-- la garantía final si alguien se salta esta comprobación.
CREATE FUNCTION public.check_signup_availability(p_email TEXT, p_rut TEXT)
RETURNS TABLE (email_taken BOOLEAN, rut_taken BOOLEAN)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT
    NULLIF(lower(trim(COALESCE(p_email, ''))), '') IS NOT NULL AND (
      EXISTS (SELECT 1 FROM auth.users u WHERE lower(u.email) = left(lower(trim(p_email)), 320))
      OR EXISTS (SELECT 1 FROM public.profiles p WHERE lower(p.email) = left(lower(trim(p_email)), 320))
    ),
    public.normalize_rut(left(p_rut, 20)) IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE public.normalize_rut(p.rut) = public.normalize_rut(left(p_rut, 20))
    );
$$;

-- Estado de la cuenta de Auth para un correo (solo backend). Permite reemplazar un
-- registro que nunca validó su correo y no enviar enlaces a cuentas inexistentes.
CREATE FUNCTION public.auth_account_status(p_email TEXT)
RETURNS TABLE (user_id UUID, email_confirmed BOOLEAN, created_at TIMESTAMPTZ)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT u.id, (u.email_confirmed_at IS NOT NULL), u.created_at
  FROM auth.users u
  WHERE lower(u.email) = left(lower(trim(COALESCE(p_email, ''))), 320)
  LIMIT 1;
$$;

-- Las cuentas que no validaron su correo en 24 horas se eliminan (y con ellas su
-- perfil, por ON DELETE CASCADE): un registro sin verificar no queda guardado.
CREATE FUNCTION public.purge_unconfirmed_accounts()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM auth.users
  WHERE email_confirmed_at IS NULL
    AND created_at < now() - interval '24 hours';
EXCEPTION WHEN insufficient_privilege THEN
  RAISE NOTICE 'Sin permiso para depurar auth.users; se omite.';
END;
$$;

-- ---------- Guardas de perfil ----------
-- Evita que un usuario se eleve a admin, altere su KYC o cambie su RUT una vez
-- verificado. La transición tenant -> owner requiere aceptación de términos.
CREATE FUNCTION public.guard_profile_privileged_fields()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  valid_manual_submission BOOLEAN;
BEGIN
  -- SQL Editor/service role (sin auth.uid) es el canal administrativo confiable.
  IF auth.uid() IS NULL OR public.is_admin() THEN
    RETURN NEW;
  END IF;

  NEW.created_at := OLD.created_at;

  IF NEW.verification_status IS DISTINCT FROM OLD.verification_status
     OR NEW.kyc_rejection_reason IS DISTINCT FROM OLD.kyc_rejection_reason
     OR NEW.kyc_data IS DISTINCT FROM OLD.kyc_data THEN
    valid_manual_submission :=
      NEW.verification_status = 'pending_review'
      AND NEW.kyc_data->>'consentGiven' = 'true'
      AND NEW.kyc_data->>'idFrontCaptured' = 'true'
      AND NEW.kyc_data->>'idBackCaptured' = 'true'
      AND NEW.kyc_data->>'photoCaptured' = 'true'
      AND NEW.kyc_data->>'criminalRecordSubmitted' = 'true'
      AND NULLIF(NEW.kyc_data->>'idFrontUrl', '') IS NOT NULL
      AND NULLIF(NEW.kyc_data->>'idBackUrl', '') IS NOT NULL
      AND NULLIF(NEW.kyc_data->>'photoUrl', '') IS NOT NULL
      AND NULLIF(NEW.kyc_data->>'criminalRecordUrl', '') IS NOT NULL
      AND NULLIF(NEW.kyc_data->>'submittedAt', '') IS NOT NULL;

    IF NOT COALESCE(valid_manual_submission, false) THEN
      RAISE EXCEPTION 'Solo un administrador puede modificar el estado o los datos KYC, excepto al enviar una solicitud completa para revisión manual';
    END IF;
  END IF;

  IF OLD.verification_status = 'verified'
     AND public.normalize_rut(NEW.rut) IS DISTINCT FROM public.normalize_rut(OLD.rut) THEN
    RAISE EXCEPTION 'Tu identidad ya fue verificada: para cambiar el RUT contacta a soporte';
  END IF;

  IF NEW.role IS DISTINCT FROM OLD.role AND NOT (
    OLD.role = 'tenant' AND NEW.role = 'owner'
    AND NEW.owner_terms_accepted IS TRUE
    AND NEW.owner_application_date IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Cambio de rol no autorizado';
  END IF;

  IF NEW.owner_terms_accepted IS DISTINCT FROM OLD.owner_terms_accepted
     AND NEW.owner_terms_accepted IS NOT TRUE THEN
    RAISE EXCEPTION 'La aceptación de términos no se puede retirar';
  END IF;

  RETURN NEW;
END;
$$;

-- Solo un administrador puede suspender o reactivar cuentas (RF-32).
CREATE FUNCTION public.guard_profile_suspension()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public.is_trusted_context() OR public.is_admin() THEN
    IF NEW.is_suspended AND NOT OLD.is_suspended THEN
      NEW.suspended_at := now();
    ELSIF NOT NEW.is_suspended THEN
      NEW.suspended_at := NULL;
      NEW.suspended_reason := NULL;
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.is_suspended IS DISTINCT FROM OLD.is_suspended
     OR NEW.suspended_reason IS DISTINCT FROM OLD.suspended_reason
     OR NEW.suspended_at IS DISTINCT FROM OLD.suspended_at THEN
    RAISE EXCEPTION 'Solo un administrador puede suspender o reactivar cuentas';
  END IF;
  RETURN NEW;
END;
$$;

-- Historial de verificación de identidad (RF-30/31).
CREATE FUNCTION public.track_kyc_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_open_id TEXT;
  v_submitted TIMESTAMPTZ;
BEGIN
  IF NEW.verification_status IS NOT DISTINCT FROM OLD.verification_status THEN
    RETURN NEW;
  END IF;

  IF NEW.verification_status = 'pending_review' THEN
    BEGIN
      v_submitted := NULLIF(NEW.kyc_data->>'submittedAt', '')::timestamptz;
    EXCEPTION WHEN OTHERS THEN
      v_submitted := NULL;
    END;
    INSERT INTO public.kyc_verifications (user_id, status, submitted_at)
    VALUES (NEW.id, 'pending_review', COALESCE(v_submitted, now()));
    PERFORM public.write_audit('KYC_SUBMITTED', 'security', NEW.id::text, jsonb_build_object('userId', NEW.id));
  ELSIF NEW.verification_status IN ('verified', 'rejected') THEN
    SELECT id INTO v_open_id
    FROM public.kyc_verifications
    WHERE user_id = NEW.id AND status = 'pending_review'
    ORDER BY submitted_at DESC
    LIMIT 1;

    IF v_open_id IS NULL THEN
      INSERT INTO public.kyc_verifications (user_id, status, submitted_at, resolved_at, resolved_by, rejection_reason)
      VALUES (NEW.id, NEW.verification_status, now(), now(), auth.uid(), NEW.kyc_rejection_reason);
    ELSE
      UPDATE public.kyc_verifications
      SET status = NEW.verification_status,
          resolved_at = now(),
          resolved_by = auth.uid(),
          rejection_reason = CASE WHEN NEW.verification_status = 'rejected' THEN NEW.kyc_rejection_reason END
      WHERE id = v_open_id;
    END IF;

    PERFORM public.write_audit(
      CASE WHEN NEW.verification_status = 'verified' THEN 'KYC_APPROVED' ELSE 'KYC_REJECTED' END,
      'security',
      COALESCE(auth.uid()::text, 'system'),
      jsonb_build_object('targetUserId', NEW.id, 'reason', NEW.kyc_rejection_reason)
    );
    PERFORM public.notify_user(
      NEW.id,
      CASE WHEN NEW.verification_status = 'verified'
        THEN 'Verificación de identidad aprobada'
        ELSE 'Verificación de identidad rechazada' END,
      CASE WHEN NEW.verification_status = 'verified'
        THEN 'Tu identidad fue verificada por el equipo de Spotly. Ya puedes reservar y publicar espacios.'
        ELSE 'Tu solicitud fue rechazada. Motivo: ' || COALESCE(NEW.kyc_rejection_reason, 'no informado') || '. Puedes volver a enviar tus documentos.' END,
      CASE WHEN NEW.verification_status = 'verified' THEN 'success' ELSE 'warning' END,
      '/onboarding'
    );
  END IF;

  RETURN NEW;
END;
$$;

-- ---------- Bloqueo por intentos fallidos de inicio de sesión (RNF-04) ----------
CREATE FUNCTION public.login_lock_status(p_email TEXT, p_ip TEXT)
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object(
    'locked', COALESCE(max(locked_until) > now(), false),
    'locked_until', CASE WHEN max(locked_until) > now() THEN max(locked_until) END
  )
  FROM public.login_attempts
  WHERE ip = COALESCE(NULLIF(trim(p_ip), ''), 'desconocida')
    AND email IN (lower(trim(p_email)), '*');
$$;

CREATE FUNCTION public.purge_old_login_attempts()
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  DELETE FROM public.login_attempts
  WHERE updated_at < now() - interval '1 day'
    AND (locked_until IS NULL OR locked_until < now());
$$;

-- Incrementa un contador con ventana deslizante y lo bloquea al llegar al máximo.
CREATE FUNCTION public.bump_login_counter(p_key TEXT, p_ip TEXT, p_max INTEGER)
RETURNS public.login_attempts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c_window CONSTANT INTERVAL := interval '15 minutes';
  c_lock CONSTANT INTERVAL := interval '15 minutes';
  v_row public.login_attempts;
BEGIN
  INSERT INTO public.login_attempts AS la (email, ip, failed_count, first_failed_at, updated_at)
  VALUES (p_key, p_ip, 1, now(), now())
  ON CONFLICT (email, ip) DO UPDATE SET
    failed_count = CASE
      WHEN la.first_failed_at IS NULL
        OR la.first_failed_at < now() - c_window
        OR (la.locked_until IS NOT NULL AND la.locked_until <= now())
      THEN 1 ELSE la.failed_count + 1 END,
    first_failed_at = CASE
      WHEN la.first_failed_at IS NULL
        OR la.first_failed_at < now() - c_window
        OR (la.locked_until IS NOT NULL AND la.locked_until <= now())
      THEN now() ELSE la.first_failed_at END,
    locked_until = CASE
      WHEN la.locked_until IS NOT NULL AND la.locked_until <= now()
      THEN NULL ELSE la.locked_until END,
    updated_at = now()
  RETURNING * INTO v_row;

  IF v_row.failed_count >= p_max AND (v_row.locked_until IS NULL OR v_row.locked_until <= now()) THEN
    UPDATE public.login_attempts SET locked_until = now() + c_lock
    WHERE email = p_key AND ip = p_ip
    RETURNING * INTO v_row;
  END IF;
  RETURN v_row;
END;
$$;

CREATE FUNCTION public.register_failed_login(p_email TEXT, p_ip TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c_max_per_account CONSTANT INTEGER := 5;
  c_max_per_ip CONSTANT INTEGER := 20;
  v_email TEXT := left(lower(trim(COALESCE(p_email, ''))), 320);
  v_ip TEXT := left(COALESCE(NULLIF(trim(p_ip), ''), 'desconocida'), 100);
  v_account public.login_attempts;
  v_global public.login_attempts;
  v_locked BOOLEAN;
BEGIN
  IF v_email = '' THEN
    RETURN jsonb_build_object('locked', false);
  END IF;

  -- Mantenimiento liviano: se purgan registros vencidos en ~1 de cada 50 llamadas.
  IF random() < 0.02 THEN
    PERFORM public.purge_old_login_attempts();
  END IF;

  v_account := public.bump_login_counter(v_email, v_ip, c_max_per_account);
  v_global := public.bump_login_counter('*', v_ip, c_max_per_ip);
  v_locked := COALESCE(v_account.locked_until > now(), false) OR COALESCE(v_global.locked_until > now(), false);

  IF v_locked AND (v_account.failed_count = c_max_per_account OR v_global.failed_count = c_max_per_ip) THEN
    PERFORM public.write_audit(
      'ACCOUNT_TEMPORARILY_LOCKED', 'security',
      COALESCE((SELECT id::text FROM public.profiles WHERE lower(email) = v_email), 'anonymous'),
      jsonb_build_object('email', v_email, 'failedAttempts', v_account.failed_count,
                         'ipAttempts', v_global.failed_count),
      v_ip
    );
  END IF;

  RETURN jsonb_build_object(
    'locked', v_locked,
    'locked_until', GREATEST(v_account.locked_until, v_global.locked_until),
    'remaining', GREATEST(c_max_per_account - v_account.failed_count, 0)
  );
END;
$$;

CREATE FUNCTION public.reset_login_attempts(p_email TEXT, p_ip TEXT)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  DELETE FROM public.login_attempts
  WHERE email = lower(trim(p_email)) AND ip = COALESCE(NULLIF(trim(p_ip), ''), 'desconocida');
$$;

-- ---------- Espacios: campos protegidos (RNF-06) ----------
CREATE FUNCTION public.guard_space_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public.is_trusted_context() OR public.is_admin() THEN
    RETURN NEW;
  END IF;

  IF EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND is_suspended) THEN
    RAISE EXCEPTION 'Tu cuenta está suspendida: no puedes publicar ni modificar espacios';
  END IF;

  NEW.title := trim(NEW.title);

  -- Amoblado = el arriendo lleva IVA: solo puede cobrarlo quien tiene inicio de
  -- actividades al día en el SII (ver 7e). Los espacios ya amoblados no se tocan.
  -- Con la carpeta tributaria recién subida (por revisar) se puede publicar: el espacio
  -- queda en revisión y el administrador revisa ambos antes de aprobarlo.
  IF TG_OP = 'INSERT' AND NOT public.owner_can_publish(auth.uid()) THEN
    RAISE EXCEPTION 'Antes de publicar sube tu carpeta tributaria del SII o declara que no estás obligado a iniciar actividades (Ley 21.713).';
  END IF;
  IF COALESCE(NEW.is_furnished, false)
     AND (TG_OP = 'INSERT' OR NOT COALESCE(OLD.is_furnished, false))
     AND NOT public.owner_tax_ok(CASE WHEN TG_OP = 'INSERT' THEN auth.uid() ELSE OLD.owner_id END)
     AND NOT (NEW.status = 'pending_approval'
              AND public.owner_tax_pending(CASE WHEN TG_OP = 'INSERT' THEN auth.uid() ELSE OLD.owner_id END)) THEN
    RAISE EXCEPTION 'Para publicar un espacio amoblado necesitas inicio de actividades y cumplimiento tributario al día en el SII. Revisa tu situación tributaria o publícalo sin amoblar.';
  END IF;

  -- Nombre y RUT del propietario salen del perfil, no del cliente (se copian
  -- después a reservas y contratos).
  SELECT COALESCE(NULLIF(trim(p.full_name), ''), NEW.owner_name),
         COALESCE(NULLIF(p.rut, ''), NEW.owner_rut)
    INTO NEW.owner_name, NEW.owner_rut
  FROM public.profiles p
  WHERE p.id = CASE WHEN TG_OP = 'INSERT' THEN auth.uid() ELSE OLD.owner_id END;

  IF TG_OP = 'INSERT' THEN
    NEW.owner_id := auth.uid();
    IF EXISTS (
      SELECT 1 FROM public.spaces s
      WHERE s.owner_id = NEW.owner_id
        AND lower(trim(s.title)) = lower(NEW.title)
        AND lower(trim(s.address)) = lower(trim(NEW.address))
    ) THEN
      RAISE EXCEPTION 'Ya publicaste un espacio con el mismo nombre y dirección';
    END IF;
    -- Toda publicación nueva pasa por moderación y parte sin valoraciones.
    NEW.status := 'pending_approval';
    NEW.is_verified := false;
    NEW.rating := 0;
    NEW.reviews_count := 0;
    NEW.created_at := now();
    NEW.owner_verified := COALESCE(
      (SELECT verification_status = 'verified' FROM public.profiles WHERE id = auth.uid()), false);
  ELSE
    -- La reputación y la verificación solo las cambia el sistema o un admin.
    NEW.rating := OLD.rating;
    NEW.reviews_count := OLD.reviews_count;
    NEW.is_verified := OLD.is_verified;
    NEW.owner_verified := OLD.owner_verified;
    NEW.owner_id := OLD.owner_id;
    NEW.created_at := OLD.created_at;
    -- El propietario puede pausar/reactivar una publicación aprobada, pero no autoaprobarse.
    IF OLD.status = 'pending_approval' AND NEW.status = 'active' THEN
      NEW.status := OLD.status;
    END IF;
    -- Eliminar se hace solo con owner_delete_space() (valida reservas activas) y una
    -- publicación eliminada no se puede reactivar.
    IF OLD.status = 'deleted' OR NEW.status = 'deleted' THEN
      NEW.status := OLD.status;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- Un espacio con historial (reservas) no se borra: se pausa. Mensaje claro en vez
-- del error genérico de llave foránea.
CREATE FUNCTION public.guard_space_delete()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.reservations r WHERE r.space_id = OLD.id) THEN
    RAISE EXCEPTION 'Este espacio tiene reservas registradas: no se puede eliminar, solo pausar';
  END IF;
  RETURN OLD;
END;
$$;

-- ---------- Descuentos (RF-21) ----------
-- Calcula el descuento aplicable sobre el subtotal (no sobre comisión ni garantía).
CREATE FUNCTION public.compute_discount(p_code TEXT, p_subtotal NUMERIC)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.discount_codes;
  v_amount NUMERIC;
BEGIN
  IF p_code IS NULL OR trim(p_code) = '' THEN
    RETURN jsonb_build_object('valid', false, 'discount_clp', 0, 'message', 'Sin código');
  END IF;

  SELECT * INTO v FROM public.discount_codes WHERE code = upper(trim(left(p_code, 30)));
  IF NOT FOUND OR NOT v.active THEN
    RETURN jsonb_build_object('valid', false, 'discount_clp', 0, 'message', 'El código no existe o no está activo');
  END IF;
  IF v.valid_from IS NOT NULL AND public.chile_today() < v.valid_from THEN
    RETURN jsonb_build_object('valid', false, 'discount_clp', 0, 'message', 'El código aún no está vigente');
  END IF;
  IF v.valid_until IS NOT NULL AND public.chile_today() > v.valid_until THEN
    RETURN jsonb_build_object('valid', false, 'discount_clp', 0, 'message', 'El código está vencido');
  END IF;
  IF v.max_uses IS NOT NULL AND v.used_count >= v.max_uses THEN
    RETURN jsonb_build_object('valid', false, 'discount_clp', 0, 'message', 'El código alcanzó su límite de usos');
  END IF;

  v_amount := round(GREATEST(COALESCE(p_subtotal, 0), 0) * v.percent_off / 100.0);
  IF v.max_discount_clp IS NOT NULL THEN
    v_amount := LEAST(v_amount, v.max_discount_clp);
  END IF;

  RETURN jsonb_build_object(
    'valid', true,
    'code', v.code,
    'percent_off', v.percent_off,
    'max_discount_clp', v.max_discount_clp,
    'discount_clp', v_amount,
    'message', v.percent_off || '% de descuento aplicado'
  );
END;
$$;

-- ---------- Reservas: retención de pago, montos, cancelación y reembolso ----------
-- Libera bloques retenidos por pagos que no se completaron (20 minutos).
CREATE FUNCTION public.release_expired_payment_holds(p_space_id TEXT DEFAULT NULL)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_count INTEGER;
  v_prev TEXT := public.begin_trusted();
BEGIN
  UPDATE public.reservations
  SET status = 'cancelled',
      payment_status = 'failed',
      cancelled_at = now(),
      cancellation_reason = 'El pago no se completó dentro de 20 minutos; el horario fue liberado'
  WHERE status = 'pending'
    AND payment_status = 'pending'
    AND created_at < now() - interval '20 minutes'
    AND (p_space_id IS NULL OR space_id = p_space_id);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  PERFORM public.end_trusted(v_prev);
  RETURN v_count;
END;
$$;

-- Montos esperados según la tarifa publicada (misma regla que src/utils/pricing.ts):
--   arriendo neto = unidades × tarifa
--   IVA del arriendo = 19 % del arriendo neto (solo si el espacio es amoblado/equipado)
--   subtotal = arriendo neto + IVA del arriendo
--   comisión Spotly = 5 % del arriendo neto + 19 % de IVA sobre esa comisión
-- La garantía solo se cobra en arriendos mensuales y solo si el propietario la exige.
CREATE FUNCTION public.expected_reservation_amounts(
  p_space public.spaces,
  p_price_unit TEXT,
  p_start DATE,
  p_end DATE,
  p_hour_start INTEGER,
  p_hour_end INTEGER
)
RETURNS JSONB
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_days INTEGER := (p_end - p_start) + 1;
  v_units INTEGER;
  v_price NUMERIC;
  v_net NUMERIC;
  v_rent_iva NUMERIC;
  v_subtotal NUMERIC;
  v_fee NUMERIC;
  v_deposit NUMERIC;
BEGIN
  IF p_price_unit = 'hour' THEN
    v_units := GREATEST(COALESCE(p_hour_end - p_hour_start, 1), 1);
    v_price := NULLIF(p_space.price_per_hour, 0);
  ELSIF p_price_unit = 'month' THEN
    v_units := GREATEST(ceil(v_days / 30.0)::int, 1);
    v_price := NULLIF(p_space.price_per_month, 0);
  ELSE
    v_units := GREATEST(v_days, 1);
    v_price := p_space.price_per_day;
  END IF;

  -- Sin tarifa publicada para la modalidad no hay precio que cobrar.
  IF v_price IS NULL THEN
    RAISE EXCEPTION 'El espacio no tiene tarifa publicada para esta modalidad de arriendo';
  END IF;

  v_net := v_units * v_price;
  v_rent_iva := CASE WHEN COALESCE(p_space.is_furnished, false) THEN round(v_net * 0.19) ELSE 0 END;
  v_subtotal := v_net + v_rent_iva;
  v_fee := round(round(v_net * 0.05) * 1.19);
  v_deposit := CASE
    WHEN p_price_unit = 'month' AND COALESCE(p_space.security_deposit, 0) > 0 THEN round(p_space.security_deposit)
    ELSE 0
  END;

  RETURN jsonb_build_object(
    'units', v_units,
    'subtotal', v_subtotal,
    'rent_iva', v_rent_iva,
    'platform_fee', v_fee,
    'deposit', v_deposit
  );
END;
$$;

CREATE FUNCTION public.guard_reservation_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_space public.spaces;
  v_expected JSONB;
  v_unit TEXT;
  v_code TEXT;
  v_percent INTEGER;
  v_max_discount NUMERIC;
  v_hours TEXT[];
  v_open INTEGER;
  v_close INTEGER;
  v_dow INTEGER;
BEGIN
  IF public.is_trusted_context() THEN
    RETURN NEW;
  END IF;

  IF EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND is_suspended) THEN
    RAISE EXCEPTION 'Tu cuenta está suspendida: no puedes realizar reservas';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND verification_status = 'verified')
     AND NOT public.is_admin() THEN
    RAISE EXCEPTION 'Debes tener tu identidad verificada por un administrador para reservar';
  END IF;

  SELECT * INTO v_space FROM public.spaces WHERE id = NEW.space_id;
  IF NOT FOUND OR v_space.status <> 'active' THEN
    RAISE EXCEPTION 'El espacio no está disponible para reservas';
  END IF;
  IF v_space.owner_id = auth.uid() THEN
    RAISE EXCEPTION 'No puedes reservar un espacio que tú publicaste';
  END IF;

  IF NEW.start_date < public.chile_today() THEN
    RAISE EXCEPTION 'La fecha de la reserva debe ser desde el día actual hacia adelante';
  END IF;
  -- Arriendo por hora para hoy: la franja no puede haber comenzado (hora de Chile).
  IF NEW.start_date = public.chile_today() AND NEW.hour_start IS NOT NULL
     AND NEW.hour_start <= extract(hour FROM (now() AT TIME ZONE 'America/Santiago'))::int THEN
    RAISE EXCEPTION 'Esa hora ya pasó: elige una franja desde las %:00',
      lpad((extract(hour FROM (now() AT TIME ZONE 'America/Santiago'))::int + 1)::text, 2, '0');
  END IF;
  -- Arriendo por hora dentro del horario de atención del espacio
  -- (texto del formulario: "Lun-Vie 08:00-20:00", misma regla que src/utils/schedule.ts).
  IF NEW.hour_start IS NOT NULL AND NEW.hour_end IS NOT NULL AND COALESCE(v_space.opening_hours, '') <> '' THEN
    v_hours := regexp_match(v_space.opening_hours, '(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})');
    IF v_hours IS NOT NULL THEN
      v_open := v_hours[1]::int + CASE WHEN v_hours[2]::int > 0 THEN 1 ELSE 0 END;
      v_close := LEAST(24, v_hours[3]::int);
      IF v_close > v_open AND (NEW.hour_start < v_open OR NEW.hour_end > v_close) THEN
        RAISE EXCEPTION 'Fuera del horario del espacio: se puede reservar de %:00 a %:00',
          lpad(v_open::text, 2, '0'), lpad(v_close::text, 2, '0');
      END IF;
    END IF;
    v_dow := extract(dow FROM NEW.start_date)::int; -- 0 = domingo
    IF v_space.opening_hours NOT LIKE '%24/7%' AND (
         (v_space.opening_hours LIKE 'Lun-Vie%' AND v_dow IN (0, 6))
      OR (v_space.opening_hours LIKE 'Lun-Sáb%' AND v_dow = 0)
      OR (v_space.opening_hours LIKE 'Sáb-Dom%' AND v_dow BETWEEN 1 AND 5)) THEN
      RAISE EXCEPTION 'El espacio no atiende ese día (%)', split_part(v_space.opening_hours, ' ', 1);
    END IF;
  END IF;
  IF NEW.hour_start IS NOT NULL AND NEW.hour_end IS NOT NULL
     AND NEW.start_date = NEW.end_date AND NEW.hour_end <= NEW.hour_start THEN
    RAISE EXCEPTION 'La hora de término debe ser posterior a la hora de inicio';
  END IF;

  -- Libera retenciones vencidas del mismo espacio antes de verificar la exclusión.
  PERFORM public.release_expired_payment_holds(NEW.space_id);

  -- Fechas bloqueadas por el propietario.
  IF EXISTS (
    SELECT 1 FROM public.space_blocks b
    WHERE b.space_id = NEW.space_id
      AND b.block_period && public.period_range(NEW.start_date, NEW.end_date, NEW.hour_start, NEW.hour_end)
  ) THEN
    RAISE EXCEPTION 'El propietario bloqueó esas fechas: elige otro horario';
  END IF;

  v_unit := COALESCE(NEW.price_unit, 'day');
  v_expected := public.expected_reservation_amounts(
    v_space, v_unit, NEW.start_date, NEW.end_date, NEW.hour_start, NEW.hour_end);

  IF abs(NEW.subtotal_clp - (v_expected->>'subtotal')::numeric) > 1
     OR abs(COALESCE(NEW.rent_iva_clp, 0) - (v_expected->>'rent_iva')::numeric) > 1
     OR abs(NEW.platform_fee_clp - (v_expected->>'platform_fee')::numeric) > 1
     OR abs(NEW.security_deposit_clp - (v_expected->>'deposit')::numeric) > 1 THEN
    RAISE EXCEPTION 'Monto inconsistente con la tarifa publicada (esperado subtotal %, comisión %, garantía %)',
      v_expected->>'subtotal', v_expected->>'platform_fee', v_expected->>'deposit';
  END IF;

  -- Descuento: validación y consumo en una sola sentencia UPDATE. La fila queda
  -- bloqueada hasta el fin de la transacción, por lo que dos reservas simultáneas
  -- no pueden usar el último cupo.
  NEW.discount_clp := 0;
  IF NEW.discount_code IS NOT NULL AND trim(NEW.discount_code) <> '' THEN
    UPDATE public.discount_codes d
    SET used_count = d.used_count + 1
    WHERE d.code = upper(trim(NEW.discount_code))
      AND d.active
      AND (d.valid_from IS NULL OR d.valid_from <= public.chile_today())
      AND (d.valid_until IS NULL OR d.valid_until >= public.chile_today())
      AND (d.max_uses IS NULL OR d.used_count < d.max_uses)
    RETURNING d.code, d.percent_off, d.max_discount_clp INTO v_code, v_percent, v_max_discount;

    IF v_code IS NULL THEN
      RAISE EXCEPTION 'Código de descuento inválido, vencido o sin cupos disponibles';
    END IF;
    NEW.discount_code := v_code;
    -- El descuento se calcula sobre el arriendo neto (sin IVA) y lo absorbe Spotly.
    NEW.discount_clp := round((NEW.subtotal_clp - COALESCE(NEW.rent_iva_clp, 0)) * v_percent / 100.0);
    IF v_max_discount IS NOT NULL THEN
      NEW.discount_clp := LEAST(NEW.discount_clp, v_max_discount);
    END IF;
  ELSE
    NEW.discount_code := NULL;
  END IF;

  IF abs(NEW.total_clp - (NEW.subtotal_clp + NEW.platform_fee_clp + NEW.security_deposit_clp - NEW.discount_clp)) > 1 THEN
    RAISE EXCEPTION 'El total no coincide con subtotal + comisión + garantía − descuento';
  END IF;

  -- Datos que el cliente no puede falsear: identidad del arrendatario y del espacio.
  IF NOT public.is_admin() THEN
    SELECT left(COALESCE(NULLIF(trim(p.full_name), ''), NEW.tenant_name), 200), p.email,
           COALESCE(NULLIF(p.rut, ''), NEW.tenant_rut)
      INTO NEW.tenant_name, NEW.tenant_email, NEW.tenant_rut
    FROM public.profiles p WHERE p.id = auth.uid();
  END IF;
  NEW.owner_id := v_space.owner_id;
  NEW.owner_name := v_space.owner_name;
  NEW.owner_rut := v_space.owner_rut;
  NEW.space_title := v_space.title;
  NEW.space_address := v_space.address || ', ' || v_space.commune;
  NEW.status := 'pending';
  NEW.payment_status := 'pending';
  NEW.payment_simulation := NULL;
  NEW.confirmed_at := NULL;
  NEW.paid_at := NULL;
  NEW.refund_amount_clp := NULL;
  NEW.cancelled_at := NULL;
  NEW.cancelled_by := NULL;
  NEW.dispute_status := 'none';
  NEW.created_at := now();
  RETURN NEW;
END;
$$;

-- Política de cancelación (RF-18), misma regla que src/utils/refundPolicy.ts:
--   ≥ 24 h antes del inicio: se devuelve todo (arriendo pagado + garantía + comisión)
--   < 24 h antes:              arriendo pagado + garantía (solo se cobra la comisión)
--   Si cancela el propietario o el administrador, o el propietario rechaza la
--   solicitud, se devuelve el 100 % del total.
CREATE FUNCTION public.compute_refund(
  p_res public.reservations,
  p_by_tenant BOOLEAN
)
RETURNS NUMERIC
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_start TIMESTAMP := p_res.start_date + make_interval(hours => COALESCE(p_res.hour_start, 0));
  v_hours NUMERIC := EXTRACT(EPOCH FROM (v_start - (now() AT TIME ZONE 'America/Santiago'))) / 3600.0;
  v_rent NUMERIC := GREATEST(p_res.subtotal_clp - COALESCE(p_res.discount_clp, 0), 0);
BEGIN
  IF NOT p_by_tenant THEN
    RETURN p_res.total_clp;
  END IF;
  -- Con 24 h o más se devuelve todo; con menos de 24 h solo se cobra la comisión.
  IF v_hours >= 24 THEN
    RETURN v_rent + p_res.security_deposit_clp + COALESCE(p_res.platform_fee_clp, 0);
  ELSE
    RETURN v_rent + p_res.security_deposit_clp;
  END IF;
END;
$$;

CREATE FUNCTION public.guard_reservation_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin BOOLEAN;
  v_tenant BOOLEAN;
  v_owner BOOLEAN;
  v_mutable TEXT[] := ARRAY['status', 'dispute_status', 'dispute_reason',
                            'cancellation_reason', 'updated_at', 'booking_period'];
  v_refund NUMERIC;
BEGIN
  IF public.is_trusted_context() THEN
    RETURN NEW;
  END IF;

  v_admin := public.is_admin();
  v_tenant := auth.uid() = OLD.tenant_id;
  v_owner := auth.uid() = OLD.owner_id;

  IF NOT v_admin THEN
    -- El vínculo con el contrato lo fija el disparador de contratos.
    NEW.digital_contract_id := OLD.digital_contract_id;
    -- El estado de disputa se sincroniza desde la tabla disputes; el cliente
    -- solo puede marcar la apertura (none -> opened) como parte de la reserva.
    IF NEW.dispute_status IS DISTINCT FROM OLD.dispute_status
       AND NOT (COALESCE(OLD.dispute_status, 'none') = 'none' AND NEW.dispute_status = 'opened'
                AND (v_tenant OR v_owner)) THEN
      RAISE EXCEPTION 'El estado de la disputa lo gestiona la administración';
    END IF;
    IF NEW.dispute_reason IS DISTINCT FROM OLD.dispute_reason
       AND NEW.dispute_status IS NOT DISTINCT FROM OLD.dispute_status THEN
      NEW.dispute_reason := OLD.dispute_reason;
    END IF;
  END IF;

  IF NOT v_admin AND (to_jsonb(NEW) - v_mutable) IS DISTINCT FROM (to_jsonb(OLD) - v_mutable) THEN
    RAISE EXCEPTION 'Solo se puede modificar el estado de la reserva; montos, fechas y pagos son inmutables';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NEW.status = 'cancelled' THEN
      IF OLD.status NOT IN ('pending', 'confirmed') THEN
        RAISE EXCEPTION 'Solo se pueden cancelar reservas pendientes o confirmadas';
      END IF;
      IF NOT (v_tenant OR v_owner OR v_admin) THEN
        RAISE EXCEPTION 'No autorizado para cancelar esta reserva';
      END IF;
      -- El arrendatario solo puede cancelar antes de que empiece el arriendo;
      -- después, un problema se reporta como reclamo (lo revisa administración).
      IF v_tenant AND NOT v_owner AND NOT v_admin
         AND (OLD.start_date + make_interval(hours => COALESCE(OLD.hour_start, 0)))
             <= (now() AT TIME ZONE 'America/Santiago') THEN
        RAISE EXCEPTION 'El arriendo ya comenzó y no se puede cancelar. Si hubo un problema, repórtalo desde la reserva.';
      END IF;
      v_refund := public.compute_refund(OLD, v_tenant AND NOT v_admin);
      NEW.cancelled_at := now();
      NEW.cancelled_by := auth.uid();
      NEW.cancellation_reason := COALESCE(NULLIF(trim(NEW.cancellation_reason), ''),
        CASE WHEN v_tenant THEN 'Cancelada por el arrendatario' WHEN v_owner THEN 'Cancelada por el propietario' ELSE 'Cancelada por administración' END);

    ELSIF NEW.status = 'rejected' THEN
      IF OLD.status <> 'pending' OR NOT (v_owner OR v_admin) THEN
        RAISE EXCEPTION 'Solo el propietario puede rechazar solicitudes pendientes';
      END IF;
      v_refund := OLD.total_clp;
      NEW.cancelled_at := now();
      NEW.cancelled_by := auth.uid();

    ELSIF NEW.status = 'confirmed' THEN
      IF OLD.status <> 'pending' OR NOT (v_owner OR v_admin) THEN
        RAISE EXCEPTION 'Solo el propietario puede aceptar solicitudes pendientes';
      END IF;
      IF OLD.payment_status NOT IN ('paid', 'legacy_simulated', 'not_required') THEN
        RAISE EXCEPTION 'La reserva no se puede aceptar hasta que el pago esté aprobado';
      END IF;
      IF COALESCE(OLD.end_date, OLD.start_date) < public.chile_today() THEN
        RAISE EXCEPTION 'No es posible aprobar una reserva cuya fecha ya transcurrió';
      END IF;
      NEW.confirmed_at := now();

    ELSIF NEW.status = 'completed' THEN
      IF OLD.status <> 'confirmed' OR NOT (v_owner OR v_admin) THEN
        RAISE EXCEPTION 'Solo una reserva confirmada puede marcarse como finalizada';
      END IF;

    ELSIF NOT v_admin THEN
      RAISE EXCEPTION 'Transición de estado no permitida';
    END IF;

    IF v_refund IS NOT NULL THEN
      NEW.refund_amount_clp := v_refund;
      NEW.payment_status := CASE
        WHEN OLD.payment_status = 'paid' AND v_refund > 0 THEN 'refund_pending'
        WHEN OLD.payment_status = 'pending' THEN 'failed'
        ELSE OLD.payment_status
      END;
      IF OLD.payment_status = 'pending' THEN
        NEW.refund_amount_clp := 0;
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- Auditoría y notificaciones de reservas generadas por el servidor.
CREATE FUNCTION public.reservation_events()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_status_text TEXT;
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.write_audit('RESERVATION_CREATED', 'info', NEW.tenant_id::text,
      jsonb_build_object('reservationId', NEW.id, 'spaceId', NEW.space_id, 'totalClp', NEW.total_clp,
                         'subtotalClp', NEW.subtotal_clp, 'tenantFeeClp', NEW.platform_fee_clp,
                         'ownerCommissionRate', NEW.owner_commission_rate,
                         'ownerCommissionClp', NEW.owner_commission_clp,
                         'ownerCommissionReason', NEW.owner_commission_reason,
                         'discountClp', NEW.discount_clp, 'period', NEW.booking_period::text));
    RETURN NEW;
  END IF;

  IF NEW.discount_code IS NOT NULL AND OLD.payment_status = 'pending' AND NEW.payment_status = 'failed' THEN
    UPDATE public.discount_codes
    SET used_count = GREATEST(used_count - 1, 0)
    WHERE code = NEW.discount_code;
  END IF;

  IF NEW.payment_status IS DISTINCT FROM OLD.payment_status AND NEW.payment_status = 'paid' THEN
    PERFORM public.notify_user(NEW.owner_id, 'Nueva reserva pagada',
      format('"%s" fue reservado del %s al %s por %s. %s', NEW.space_title, NEW.start_date, NEW.end_date, NEW.tenant_name,
        CASE WHEN NEW.status = 'pending' THEN 'Debes aceptarla o rechazarla.' ELSE 'Quedó confirmada automáticamente.' END),
      'info', '/owner');
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    v_status_text := CASE NEW.status
      WHEN 'confirmed' THEN 'confirmada'
      WHEN 'cancelled' THEN 'cancelada'
      WHEN 'rejected' THEN 'rechazada'
      WHEN 'completed' THEN 'finalizada'
      ELSE NEW.status END;

    -- Reserva finalizada y pagada: queda pendiente la liquidación al propietario.
    -- Recibe el arriendo menos su comisión; el descuento lo absorbe Spotly.
    -- Con un reclamo abierto la liquidación queda retenida.
    IF NEW.status = 'completed' AND NEW.payment_status IN ('paid', 'partially_refunded', 'refund_pending') THEN
      INSERT INTO public.owner_payouts (reservation_id, owner_id, gross_clp, platform_fee_clp, discount_clp,
                                        owner_commission_clp, amount_clp, status)
      VALUES (NEW.id, NEW.owner_id, NEW.subtotal_clp, NEW.platform_fee_clp, NEW.discount_clp,
              NEW.owner_commission_clp, GREATEST(NEW.subtotal_clp - NEW.owner_commission_clp, 0),
              CASE WHEN COALESCE(NEW.dispute_status, 'none') IN ('opened', 'in_review') THEN 'on_hold' ELSE 'pending' END)
      ON CONFLICT (reservation_id) DO NOTHING;
    END IF;

    PERFORM public.write_audit('RESERVATION_STATUS_CHANGED',
      CASE WHEN NEW.status IN ('cancelled', 'rejected') THEN 'warning' ELSE 'info' END,
      COALESCE(auth.uid()::text, 'system'),
      jsonb_build_object('reservationId', NEW.id, 'from', OLD.status, 'to', NEW.status,
                         'refundAmountClp', NEW.refund_amount_clp, 'paymentStatus', NEW.payment_status,
                         'reason', NEW.cancellation_reason));

    PERFORM public.notify_user(NEW.tenant_id, 'Reserva ' || v_status_text,
      format('Tu reserva de "%s" (%s) está %s.%s', NEW.space_title, NEW.start_date, v_status_text,
        CASE WHEN COALESCE(NEW.refund_amount_clp, 0) > 0
          THEN format(' Reembolso: $%s CLP.', to_char(NEW.refund_amount_clp, 'FM999G999G999'))
          ELSE '' END),
      CASE WHEN NEW.status IN ('confirmed', 'completed') THEN 'success' ELSE 'warning' END,
      '/my-bookings');

    IF auth.uid() IS DISTINCT FROM NEW.owner_id AND NEW.status IN ('cancelled', 'completed') THEN
      PERFORM public.notify_user(NEW.owner_id, 'Reserva ' || v_status_text,
        format('La reserva de "%s" (%s) está %s.', NEW.space_title, NEW.start_date, v_status_text),
        'info', '/owner');
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- Ocupación pública de un espacio (sin datos personales) para el calendario (RF-14).
CREATE FUNCTION public.get_space_occupancy(p_space_id TEXT)
RETURNS TABLE (
  start_date DATE,
  end_date DATE,
  hour_start INTEGER,
  hour_end INTEGER,
  rental_modality TEXT,
  duration_units NUMERIC,
  total_days INTEGER,
  status TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT r.start_date, r.end_date, r.hour_start, r.hour_end, r.rental_modality,
         r.duration_units, r.total_days, r.status
  FROM public.reservations r
  JOIN public.spaces s ON s.id = r.space_id AND s.status = 'active'
  WHERE r.space_id = p_space_id
    AND r.status IN ('pending', 'confirmed')
    AND r.end_date >= public.chile_today() - 1
    -- Las retenciones de pago vencidas ya no ocupan el calendario.
    AND NOT (r.status = 'pending' AND r.payment_status = 'pending' AND r.created_at < now() - interval '20 minutes')
  UNION ALL
  SELECT b.start_date, b.end_date, b.hour_start, b.hour_end,
         CASE WHEN b.hour_start IS NOT NULL THEN 'por_hora' ELSE 'por_dia' END,
         NULL::numeric, (b.end_date - b.start_date) + 1, 'blocked'
  FROM public.space_blocks b
  JOIN public.spaces s ON s.id = b.space_id AND s.status = 'active'
  WHERE b.space_id = p_space_id
    AND b.end_date >= public.chile_today() - 1;
$$;

-- Eliminar una publicación (propietario o administración).
--   · Con reservas pendientes/confirmadas que aún no terminan: no se permite.
--   · Sin ninguna reserva en su historial: se borra.
--   · Con historial (contratos y pagos que deben conservarse): se archiva con
--     status = 'deleted'; deja de verse en el catálogo y en los paneles.
-- Devuelve 'deleted' o 'archived'.
CREATE FUNCTION public.owner_delete_space(p_space_id TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_space public.spaces;
  v_prev TEXT;
BEGIN
  SELECT * INTO v_space FROM public.spaces WHERE id = p_space_id;
  IF NOT FOUND OR v_space.status = 'deleted' THEN
    RAISE EXCEPTION 'La publicación no existe o ya fue eliminada';
  END IF;
  IF NOT (public.is_admin() OR v_space.owner_id = auth.uid()) THEN
    RAISE EXCEPTION 'Solo el propietario puede eliminar esta publicación';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.reservations r
    WHERE r.space_id = p_space_id
      AND r.status IN ('pending', 'confirmed')
      AND r.end_date >= public.chile_today()
  ) THEN
    RAISE EXCEPTION 'Esta publicación tiene reservas activas o próximas: cancélalas o espera a que terminen antes de eliminarla';
  END IF;

  v_prev := public.begin_trusted();
  IF EXISTS (SELECT 1 FROM public.reservations r WHERE r.space_id = p_space_id) THEN
    UPDATE public.spaces SET status = 'deleted' WHERE id = p_space_id;
    DELETE FROM public.space_blocks WHERE space_id = p_space_id;
    PERFORM public.end_trusted(v_prev);
    PERFORM public.write_audit('SPACE_ARCHIVED', 'warning', COALESCE(auth.uid()::text, 'sistema'),
      jsonb_build_object('spaceId', p_space_id, 'title', v_space.title));
    RETURN 'archived';
  END IF;

  DELETE FROM public.spaces WHERE id = p_space_id;
  PERFORM public.end_trusted(v_prev);
  PERFORM public.write_audit('SPACE_DELETED', 'warning', COALESCE(auth.uid()::text, 'sistema'),
    jsonb_build_object('spaceId', p_space_id, 'title', v_space.title));
  RETURN 'deleted';
END;
$$;

-- Dirección exacta y RUT del propietario: solo para el propietario, administración
-- y quien tiene una reserva o visita en el espacio.
CREATE FUNCTION public.get_spaces_private_details()
RETURNS TABLE (space_id TEXT, owner_rut TEXT, address TEXT, avaluo_fiscal_clp NUMERIC)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  -- plpgsql: el cuerpo se valida al ejecutarse (avaluo_fiscal_clp se agrega más abajo).
  RETURN QUERY
  -- El avalúo fiscal solo para el propietario y el administrador; el arrendatario
  -- con reserva ve RUT del propietario y dirección, pero no sus datos tributarios.
  SELECT s.id, s.owner_rut, s.address,
         CASE WHEN public.is_admin() OR s.owner_id = auth.uid() THEN s.avaluo_fiscal_clp END
  FROM public.spaces s
  WHERE public.is_admin()
     OR s.owner_id = auth.uid()
     OR EXISTS (
       SELECT 1 FROM public.reservations r
       WHERE r.space_id = s.id
         AND r.tenant_id = auth.uid()
         AND r.status IN ('pending', 'confirmed', 'completed')
     )
     -- Solo visitas que el propietario aceptó (una solicitud pendiente no basta).
     OR EXISTS (
       SELECT 1 FROM public.visit_requests v
       WHERE v.space_id = s.id
         AND v.tenant_id = auth.uid()
         AND v.status IN ('confirmed', 'completed')
     );
END;
$$;

-- ---------- Visitas: datos confiables y transiciones ----------
CREATE FUNCTION public.guard_visit_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_space public.spaces;
  v_tenant BOOLEAN;
  v_owner BOOLEAN;
BEGIN
  IF public.is_trusted_context() OR public.is_admin() THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND is_suspended) THEN
      RAISE EXCEPTION 'Tu cuenta está suspendida: no puedes agendar visitas';
    END IF;
    SELECT * INTO v_space FROM public.spaces WHERE id = NEW.space_id;
    IF NOT FOUND OR v_space.status <> 'active' THEN
      RAISE EXCEPTION 'El espacio no está disponible para visitas';
    END IF;
    IF v_space.owner_id = auth.uid() THEN
      RAISE EXCEPTION 'No puedes agendar una visita a tu propio espacio';
    END IF;
    IF NEW.visit_date < public.chile_today() THEN
      RAISE EXCEPTION 'La fecha de la visita debe ser desde hoy en adelante';
    END IF;

    NEW.tenant_id := auth.uid();
    SELECT left(COALESCE(NULLIF(trim(p.full_name), ''), NEW.tenant_name), 200), p.email,
           COALESCE(NULLIF(NEW.tenant_phone, ''), NULLIF(p.phone, ''), '')
      INTO NEW.tenant_name, NEW.tenant_email, NEW.tenant_phone
    FROM public.profiles p WHERE p.id = auth.uid();
    NEW.owner_id := v_space.owner_id;
    NEW.owner_name := v_space.owner_name;
    NEW.owner_rut := v_space.owner_rut;
    NEW.space_title := v_space.title;
    -- La dirección exacta se entrega cuando el propietario acepta la visita.
    NEW.space_address := v_space.commune || ', ' || v_space.region;
    NEW.space_image := COALESCE(v_space.images[1], NEW.space_image);
    NEW.status := 'pending';
    NEW.created_at := now();
    RETURN NEW;
  END IF;

  -- UPDATE: los datos de la visita son inmutables; solo cambia el estado.
  v_tenant := auth.uid() = OLD.tenant_id;
  v_owner := auth.uid() = OLD.owner_id;
  IF (to_jsonb(NEW) - 'status') IS DISTINCT FROM (to_jsonb(OLD) - 'status') THEN
    RAISE EXCEPTION 'Solo se puede cambiar el estado de la visita';
  END IF;
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NEW.status = 'cancelled' AND OLD.status IN ('pending', 'confirmed') AND (v_tenant OR v_owner) THEN
      NULL;
    ELSIF NEW.status IN ('confirmed', 'completed') AND v_owner
          AND OLD.status IN ('pending', 'confirmed') THEN
      IF NEW.status = 'confirmed' THEN
        PERFORM public.notify_user(OLD.tenant_id, 'Visita confirmada',
          format('El propietario confirmó tu visita a "%s" el %s (%s).', OLD.space_title, OLD.visit_date, OLD.visit_time_slot),
          'success', '/space/' || OLD.space_id);
      END IF;
    ELSE
      RAISE EXCEPTION 'Transición de estado de visita no permitida';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.visit_events()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.notify_user(NEW.owner_id, 'Nueva solicitud de visita',
    format('%s quiere visitar "%s" el %s (%s). Acéptala o recházala desde tu panel.',
           NEW.tenant_name, NEW.space_title, NEW.visit_date, NEW.visit_time_slot),
    'info', '/owner');
  RETURN NEW;
END;
$$;

-- ---------- Disputas: solo las partes, con datos tomados de la reserva ----------
CREATE FUNCTION public.guard_dispute_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_res public.reservations;
  v_prev TEXT;
BEGIN
  IF TG_OP = 'INSERT' AND NOT public.is_trusted_context() AND NOT public.is_admin() THEN
    SELECT * INTO v_res FROM public.reservations WHERE id = NEW.reservation_id;
    IF NOT FOUND OR auth.uid() NOT IN (v_res.tenant_id, v_res.owner_id) THEN
      RAISE EXCEPTION 'Solo las partes de la reserva pueden abrir una disputa';
    END IF;
    NEW.space_id := v_res.space_id;
    NEW.space_title := v_res.space_title;
    NEW.tenant_id := v_res.tenant_id;
    NEW.tenant_name := v_res.tenant_name;
    NEW.tenant_rut := v_res.tenant_rut;
    NEW.owner_id := v_res.owner_id;
    NEW.owner_name := v_res.owner_name;
    NEW.owner_rut := COALESCE(v_res.owner_rut, '');
    NEW.opened_by := auth.uid();
    -- Avisa a la otra parte de la reserva.
    PERFORM public.notify_user(
      CASE WHEN auth.uid() = v_res.owner_id THEN v_res.tenant_id ELSE v_res.owner_id END,
      'Se abrió un reclamo',
      format('Hay un reclamo abierto sobre la reserva en "%s". Spotly lo revisará con ambas partes.', v_res.space_title),
      'warning', '/support');
    NEW.amount_clp := v_res.total_clp;
    NEW.subtotal_clp := v_res.subtotal_clp;
    NEW.security_deposit_clp := v_res.security_deposit_clp;
    NEW.platform_fee_clp := v_res.platform_fee_clp;
    NEW.status := 'pending';
    NEW.resolution_notes := NULL;
    NEW.resolved_at := NULL;
    NEW.created_at := now();
  ELSIF TG_OP = 'INSERT' AND NEW.owner_id IS NULL AND NEW.reservation_id IS NOT NULL THEN
    SELECT owner_id INTO NEW.owner_id FROM public.reservations WHERE id = NEW.reservation_id;
  END IF;

  IF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status
     AND NEW.status IN ('resolved_refund', 'resolved_owner') THEN
    NEW.resolved_at := COALESCE(NEW.resolved_at, now());
  END IF;

  -- Sincroniza el estado de disputa de la reserva (fuente de verdad: disputes).
  IF NEW.reservation_id IS NOT NULL THEN
    v_prev := public.begin_trusted();
    UPDATE public.reservations
    SET dispute_status = CASE NEW.status
          WHEN 'pending' THEN 'opened'
          WHEN 'investigating' THEN 'in_review'
          ELSE 'resolved' END,
        dispute_reason = COALESCE(dispute_reason, left(NEW.reason, 4000))
    WHERE id = NEW.reservation_id;
    PERFORM public.end_trusted(v_prev);
  END IF;
  RETURN NEW;
END;
$$;

-- ---------- Valoraciones: el nombre del autor sale del perfil ----------
CREATE FUNCTION public.guard_review_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public.is_trusted_context() OR public.is_admin() THEN
    RETURN NEW;
  END IF;
  SELECT left(COALESCE(NULLIF(trim(full_name), ''), NEW.tenant_name), 200) INTO NEW.tenant_name
  FROM public.profiles WHERE id = auth.uid();
  NEW.owner_reply := NULL;
  NEW.owner_replied_at := NULL;
  NEW.created_at := now();
  RETURN NEW;
END;
$$;

-- ---------- Visitas al detalle: una por visitante cada 30 minutos (KPI-04) ----------
CREATE FUNCTION public.dedupe_space_view()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.viewer_key := COALESCE(NEW.viewer_id::text, md5(COALESCE(public.request_ip(), 'sin-ip')));
  NEW.created_at := now();
  IF EXISTS (
    SELECT 1 FROM public.space_views v
    WHERE v.space_id = NEW.space_id AND v.viewer_key = NEW.viewer_key
      AND v.created_at > now() - interval '30 minutes'
  ) THEN
    RETURN NULL;  -- se descarta en silencio
  END IF;
  RETURN NEW;
END;
$$;

-- ---------- Bloqueos de calendario del propietario ----------
CREATE FUNCTION public.guard_space_block()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  SELECT owner_id INTO NEW.owner_id FROM public.spaces WHERE id = NEW.space_id;
  IF NEW.owner_id IS NULL THEN
    RAISE EXCEPTION 'El espacio no existe';
  END IF;
  IF NOT (public.is_trusted_context() OR public.is_admin() OR NEW.owner_id = auth.uid()) THEN
    RAISE EXCEPTION 'Solo el propietario puede bloquear fechas de su espacio';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.reservations r
    WHERE r.space_id = NEW.space_id AND r.status IN ('pending', 'confirmed')
      AND r.booking_period && public.period_range(NEW.start_date, NEW.end_date, NEW.hour_start, NEW.hour_end)
  ) THEN
    RAISE EXCEPTION 'Ya hay reservas activas en ese período; cancélalas antes de bloquearlo';
  END IF;
  NEW.created_at := COALESCE(NEW.created_at, now());
  RETURN NEW;
END;
$$;

-- ---------- Consentimientos: IP y agente fijados por la base; inmutables ----------
CREATE FUNCTION public.consents_before_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.ip := left(COALESCE(public.request_ip(), NEW.ip), 100);
  NEW.user_agent := COALESCE(public.request_user_agent(), left(NEW.user_agent, 500));
  NEW.created_at := now();
  RETURN NEW;
END;
$$;

-- ---------- Soporte ----------
CREATE FUNCTION public.guard_support_ticket()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NOT public.is_trusted_context() THEN
      RAISE EXCEPTION 'Usa el formulario de contacto para enviar tu solicitud';
    END IF;
    NEW.status := 'open';
    NEW.admin_reply := NULL;
    NEW.replied_by := NULL;
    NEW.replied_at := NULL;
    NEW.created_at := now();
    RETURN NEW;
  END IF;

  IF NOT (public.is_trusted_context() OR public.is_admin()) THEN
    -- El usuario solo puede cerrar su ticket.
    IF (to_jsonb(NEW) - 'status' - 'updated_at') IS DISTINCT FROM (to_jsonb(OLD) - 'status' - 'updated_at')
       OR (NEW.status IS DISTINCT FROM OLD.status AND NEW.status <> 'closed') THEN
      RAISE EXCEPTION 'Solo puedes cerrar tu solicitud de soporte';
    END IF;
  ELSIF NEW.admin_reply IS DISTINCT FROM OLD.admin_reply THEN
    NEW.replied_by := auth.uid();
    NEW.replied_at := now();
    IF NEW.user_id IS NOT NULL THEN
      PERFORM public.notify_user(NEW.user_id, 'Respuesta de soporte',
        format('Respondimos tu solicitud "%s".', NEW.subject), 'info', '/support');
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

-- ---------- Formulario de contacto (con o sin cuenta) ----------
-- Valida, limita el envío (5 por hora por correo, cuenta o IP) y avisa a los admins.
CREATE FUNCTION public.submit_support_ticket(
  p_topic TEXT,
  p_subject TEXT,
  p_message TEXT,
  p_name TEXT DEFAULT NULL,
  p_email TEXT DEFAULT NULL,
  p_reservation_id TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_name TEXT := NULLIF(trim(COALESCE(p_name, '')), '');
  v_email TEXT := lower(NULLIF(trim(COALESCE(p_email, '')), ''));
  v_ip TEXT;
  v_id TEXT;
  v_prev TEXT;
  v_admin UUID;
BEGIN
  IF v_uid IS NOT NULL THEN
    SELECT COALESCE(v_name, full_name), COALESCE(v_email, lower(email)) INTO v_name, v_email
    FROM public.profiles WHERE id = v_uid;
  END IF;
  IF v_name IS NULL OR length(v_name) < 2 THEN
    RAISE EXCEPTION 'Escribe tu nombre';
  END IF;
  IF v_email IS NULL OR v_email !~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' THEN
    RAISE EXCEPTION 'Escribe un correo válido para poder responderte';
  END IF;
  IF length(trim(COALESCE(p_message, ''))) < 10 THEN
    RAISE EXCEPTION 'Cuéntanos un poco más (mínimo 10 caracteres)';
  END IF;
  IF p_reservation_id IS NOT NULL AND (v_uid IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.reservations r WHERE r.id = p_reservation_id AND v_uid IN (r.tenant_id, r.owner_id))) THEN
    p_reservation_id := NULL;
  END IF;

  v_ip := NULLIF(left(COALESCE(public.request_ip(), ''), 64), '');
  IF length(trim(COALESCE(p_subject, ''))) < 3 THEN
    p_subject := 'Consulta';
  END IF;

  IF (SELECT count(*) FROM public.support_tickets t
      WHERE t.created_at > now() - interval '1 hour'
        AND (t.contact_email = v_email OR (v_uid IS NOT NULL AND t.user_id = v_uid)
             OR (v_ip IS NOT NULL AND t.client_ip = v_ip))) >= 5 THEN
    RAISE EXCEPTION 'Recibimos varias solicitudes tuyas en la última hora. Espera un poco antes de enviar otra.';
  END IF;

  v_prev := public.begin_trusted();
  INSERT INTO public.support_tickets (user_id, reservation_id, topic, contact_name, contact_email, client_ip, subject, message)
  VALUES (v_uid, p_reservation_id, COALESCE(p_topic, 'general'), left(v_name, 120), v_email, v_ip,
          left(trim(COALESCE(NULLIF(trim(p_subject), ''), 'Consulta')), 200), left(trim(p_message), 4000))
  RETURNING id INTO v_id;
  FOR v_admin IN SELECT id FROM public.profiles WHERE role = 'admin' LOOP
    PERFORM public.notify_user(v_admin, 'Nueva solicitud de soporte',
      format('%s escribió: "%s".', left(v_name, 60), left(trim(COALESCE(NULLIF(trim(p_subject), ''), 'Consulta')), 80)), 'info', '/admin');
  END LOOP;
  PERFORM public.end_trusted(v_prev);

  PERFORM public.write_audit('SUPPORT_TICKET_CREATED', 'info', COALESCE(v_uid::text, 'anon'),
    jsonb_build_object('ticketId', v_id, 'topic', p_topic));
  RETURN v_id;
END;
$$;

-- ---------- Derecho de supresión: anonimizar una cuenta ----------
-- Las reservas, pagos y contratos se conservan por obligación legal y tributaria;
-- se eliminan los datos personales del perfil y lo que no tiene valor legal.
CREATE FUNCTION public.admin_anonymize_user(p_user_id UUID, p_reason TEXT DEFAULT NULL)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev TEXT;
BEGIN
  IF NOT (COALESCE(public.is_admin(), false) OR COALESCE(public.is_trusted_context(), false)) THEN
    RAISE EXCEPTION 'Solo un administrador puede anonimizar cuentas';
  END IF;
  IF p_user_id = auth.uid() THEN
    RAISE EXCEPTION 'No puedes anonimizar tu propia cuenta';
  END IF;
  IF public.is_admin() AND COALESCE(trim(p_reason), '') = '' THEN
    RAISE EXCEPTION 'Indica el motivo de la eliminación';
  END IF;
  -- Con reservas en curso o próximas no se elimina: primero hay que cancelarlas o terminarlas.
  IF EXISTS (SELECT 1 FROM public.reservations r
             WHERE (r.tenant_id = p_user_id OR r.owner_id = p_user_id)
               AND r.status IN ('pending', 'confirmed') AND r.end_date >= public.chile_today()) THEN
    RAISE EXCEPTION 'Tiene reservas pendientes o próximas: cancélalas o espera que terminen antes de eliminar la cuenta';
  END IF;

  v_prev := public.begin_trusted();
  UPDATE public.spaces SET status = 'paused' WHERE owner_id = p_user_id AND status <> 'paused';
  UPDATE public.profiles
  SET full_name = 'Usuario eliminado',
      first_names = NULL, surnames = NULL,
      email = 'eliminado+' || replace(p_user_id::text, '-', '') || '@spotly.invalid',
      phone = NULL, avatar_url = NULL, birth_date = NULL, gender = 'prefiero_no_decir',
      kyc_data = '{}'::jsonb, commune = NULL, city = NULL,
      is_suspended = true,
      suspended_reason = CASE WHEN NULLIF(trim(p_reason), '') IS NULL THEN 'Cuenta anonimizada a solicitud del titular'
                              ELSE 'Cuenta eliminada por administración. Motivo: ' || left(trim(p_reason), 900) END
  WHERE id = p_user_id;
  DELETE FROM public.favorites WHERE user_id = p_user_id;
  DELETE FROM public.notifications WHERE user_id = p_user_id;
  DELETE FROM public.wallet_cards WHERE user_id = p_user_id;
  PERFORM public.end_trusted(v_prev);

  PERFORM public.write_audit('ADMIN_USER_ANONYMIZED', 'critical', COALESCE(auth.uid()::text, 'system'),
    jsonb_build_object('targetUserId', p_user_id, 'reason', p_reason));
END;
$$;

-- ---------- Mantenimiento periódico (pg_cron) ----------
-- Solicitudes pagadas que el anfitrión no aceptó a tiempo (espacios sin
-- "Reserva inmediata"): al llegar la fecha/hora de inicio se rechazan solas con
-- reembolso del 100 % (payment_status = 'refund_pending'; el cobro lo reversa
-- /api/webpay?action=refund). Las dispara el trabajo de mantenimiento.
CREATE FUNCTION public.expire_unanswered_requests()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev TEXT := public.begin_trusted();
  v_count INTEGER;
  v_hour INTEGER := extract(hour FROM (now() AT TIME ZONE 'America/Santiago'))::int;
BEGIN
  UPDATE public.reservations
  SET status = 'rejected',
      payment_status = CASE WHEN payment_status = 'paid' THEN 'refund_pending' ELSE payment_status END,
      refund_amount_clp = CASE WHEN payment_status = 'paid' THEN total_clp ELSE 0 END,
      cancelled_at = now(),
      cancellation_reason = 'El anfitrión no respondió la solicitud antes de la fecha de inicio'
  WHERE status = 'pending'
    AND payment_status IN ('paid', 'legacy_simulated', 'not_required')
    AND (start_date < public.chile_today()
         OR (start_date = public.chile_today() AND (hour_start IS NULL OR hour_start <= v_hour)));
  GET DIAGNOSTICS v_count = ROW_COUNT;
  PERFORM public.end_trusted(v_prev);
  RETURN v_count;
END;
$$;

-- Vencimiento sin depender de pg_cron: la app llama esta función al cargar las
-- reservas y cada pocos minutos. Solo toca las solicitudes de quien la llama
-- (como anfitrión o arrendatario) y aplica la misma regla que
-- expire_unanswered_requests(): al llegar la hora de inicio, rechazo con
-- devolución del 100 %.
CREATE OR REPLACE FUNCTION public.expire_my_unanswered_requests()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_prev TEXT;
  v_count INTEGER;
  v_hour INTEGER := extract(hour FROM (now() AT TIME ZONE 'America/Santiago'))::int;
BEGIN
  IF v_uid IS NULL THEN
    RETURN 0;
  END IF;
  v_prev := public.begin_trusted();
  UPDATE public.reservations
  SET status = 'rejected',
      payment_status = CASE WHEN payment_status = 'paid' THEN 'refund_pending' ELSE payment_status END,
      refund_amount_clp = CASE WHEN payment_status = 'paid' THEN total_clp ELSE 0 END,
      cancelled_at = now(),
      cancellation_reason = 'El anfitrión no respondió la solicitud antes de la fecha de inicio'
  WHERE status = 'pending'
    AND (owner_id = v_uid OR tenant_id = v_uid)
    AND payment_status IN ('paid', 'legacy_simulated', 'not_required')
    AND (start_date < public.chile_today()
         OR (start_date = public.chile_today() AND (hour_start IS NULL OR hour_start <= v_hour)));
  GET DIAGNOSTICS v_count = ROW_COUNT;
  PERFORM public.end_trusted(v_prev);
  RETURN v_count;
END;
$$;

-- Nadie puede aprobar una solicitud cuya hora de inicio ya llegó, aunque el
-- trabajo de mantenimiento todavía no la haya vencido.
CREATE OR REPLACE FUNCTION public.block_late_approval()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_hour INTEGER := extract(hour FROM (now() AT TIME ZONE 'America/Santiago'))::int;
BEGIN
  IF NEW.start_date < public.chile_today()
     OR (NEW.start_date = public.chile_today() AND (NEW.hour_start IS NULL OR NEW.hour_start <= v_hour)) THEN
    RAISE EXCEPTION 'La solicitud venció: su hora de inicio ya pasó. Se rechaza automáticamente con devolución del 100 %%.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_block_late_approval ON public.reservations;
CREATE TRIGGER trg_block_late_approval
  BEFORE UPDATE OF status ON public.reservations
  FOR EACH ROW
  WHEN (OLD.status = 'pending' AND NEW.status = 'confirmed')
  EXECUTE FUNCTION public.block_late_approval();

CREATE FUNCTION public.run_maintenance()
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  PERFORM public.release_expired_payment_holds(NULL);
  PERFORM public.expire_unanswered_requests();
  PERFORM public.complete_finished_reservations(NULL);
  PERFORM public.purge_old_login_attempts();
  PERFORM public.purge_unconfirmed_accounts();
  DELETE FROM public.space_views WHERE created_at < now() - interval '400 days';
  DELETE FROM public.notifications WHERE read AND created_at < now() - interval '180 days';
  DELETE FROM public.support_tickets WHERE status IN ('resolved', 'closed') AND updated_at < now() - interval '2 years';
END;
$$;

-- ---------- Pagos (Webpay Plus y Oneclick) ----------
CREATE FUNCTION public.payment_events()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_channel TEXT := CASE WHEN NEW.provider = 'oneclick_mall' THEN 'tu tarjeta guardada (Oneclick)' ELSE 'Webpay Plus' END;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;

  PERFORM public.write_audit(
    'PAYMENT_' || upper(NEW.status),
    CASE WHEN NEW.status IN ('failed', 'aborted') THEN 'warning' ELSE 'security' END,
    NEW.tenant_id::text,
    jsonb_build_object('paymentId', NEW.id, 'reservationId', NEW.reservation_id, 'buyOrder', NEW.buy_order,
                       'provider', NEW.provider, 'amountClp', NEW.amount_clp, 'responseCode', NEW.response_code,
                       'authorizationCode', NEW.authorization_code, 'refundedClp', NEW.refunded_amount_clp)
  );

  IF NEW.status = 'authorized' THEN
    PERFORM public.notify_user(NEW.tenant_id, 'Pago aprobado',
      format('Transbank aprobó tu pago de $%s CLP con %s (autorización %s).',
             to_char(NEW.amount_clp, 'FM999G999G999'), v_channel, NEW.authorization_code),
      'success', '/my-bookings');
  ELSIF NEW.status IN ('failed', 'aborted') THEN
    PERFORM public.notify_user(NEW.tenant_id, 'Pago no completado',
      'El pago fue rechazado o anulado. El horario quedó liberado y no se realizó ningún cargo.',
      'warning', '/my-bookings');
  ELSIF NEW.status IN ('refunded', 'partially_refunded') THEN
    PERFORM public.notify_user(NEW.tenant_id, 'Reembolso procesado',
      format('Se reversaron $%s CLP a tu medio de pago.', to_char(NEW.refunded_amount_clp, 'FM999G999G999')),
      'success', '/my-bookings');
  END IF;
  RETURN NEW;
END;
$$;

-- ---------- Contratos: SHA-256 e IP del firmante (RF-24, RF-26) ----------
CREATE FUNCTION public.contracts_before_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_res public.reservations;
BEGIN
  NEW.signer_ip := left(COALESCE(public.request_ip(), NEW.signer_ip), 100);
  NEW.created_at := now();
  -- El contrato debe corresponder a la reserva (no se reescriben campos porque el
  -- hash SHA-256 se calcula en el cliente sobre este contenido).
  IF NOT public.is_trusted_context() AND NOT public.is_admin() THEN
    SELECT * INTO v_res FROM public.reservations WHERE id = NEW.reservation_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'La reserva del contrato no existe';
    END IF;
    IF NEW.start_date <> v_res.start_date OR NEW.end_date <> v_res.end_date
       OR abs(NEW.total_clp - v_res.total_clp) > 1
       OR public.normalize_rut(NEW.tenant_rut) IS DISTINCT FROM public.normalize_rut(v_res.tenant_rut) THEN
      RAISE EXCEPTION 'El contrato no coincide con la reserva (fechas, total o RUT del arrendatario)';
    END IF;
  END IF;
  IF NEW.hash_algorithm = 'SHA-256' AND NEW.contract_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'El hash del contrato debe ser un SHA-256 hexadecimal de 64 caracteres';
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.contracts_immutable()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF public.is_trusted_context() THEN
    RETURN COALESCE(NEW, OLD);
  END IF;
  RAISE EXCEPTION '% es inmutable: no admite %', TG_TABLE_NAME, TG_OP;
END;
$$;

CREATE FUNCTION public.contract_events()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev TEXT := public.begin_trusted();
BEGIN
  UPDATE public.reservations SET digital_contract_id = NEW.id WHERE id = NEW.reservation_id;
  PERFORM public.end_trusted(v_prev);
  PERFORM public.write_audit('CONTRACT_SIGNED', 'security', COALESCE(auth.uid()::text, 'system'),
    jsonb_build_object('contractId', NEW.id, 'reservationId', NEW.reservation_id,
                       'hash', NEW.contract_hash, 'algorithm', NEW.hash_algorithm, 'signerIp', NEW.signer_ip));
  RETURN NEW;
END;
$$;

-- ---------- Valoraciones (RF-29) ----------
CREATE FUNCTION public.guard_review_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.updated_at := now();
  IF public.is_trusted_context() OR public.is_admin() THEN
    RETURN NEW;
  END IF;
  NEW.space_id := OLD.space_id;
  NEW.reservation_id := OLD.reservation_id;
  NEW.tenant_id := OLD.tenant_id;
  NEW.created_at := OLD.created_at;
  IF auth.uid() = OLD.tenant_id THEN
    -- El autor edita su calificación y comentario, no la respuesta.
    NEW.owner_reply := OLD.owner_reply;
    NEW.owner_replied_at := OLD.owner_replied_at;
  ELSE
    -- El propietario solo responde.
    NEW.rating := OLD.rating;
    NEW.comment := OLD.comment;
    NEW.tenant_name := OLD.tenant_name;
    IF NEW.owner_reply IS DISTINCT FROM OLD.owner_reply THEN
      NEW.owner_replied_at := now();
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.refresh_space_rating()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_space TEXT := COALESCE(NEW.space_id, OLD.space_id);
  v_owner UUID;
  v_prev TEXT := public.begin_trusted();
BEGIN
  UPDATE public.spaces s
  SET rating = COALESCE((SELECT round(avg(rating)::numeric, 1) FROM public.reviews WHERE space_id = v_space), 0),
      reviews_count = (SELECT count(*) FROM public.reviews WHERE space_id = v_space)
  WHERE s.id = v_space
  RETURNING owner_id INTO v_owner;
  PERFORM public.end_trusted(v_prev);

  IF TG_OP = 'INSERT' THEN
    PERFORM public.notify_user(v_owner, 'Nueva valoración',
      format('%s calificó tu espacio con %s/5. Puedes responder desde el detalle de la publicación.', NEW.tenant_name, NEW.rating),
      'info', '/space/' || v_space);
  END IF;
  RETURN NULL;
END;
$$;

-- ---------- Reportes y suspensión (RF-32) ----------
CREATE FUNCTION public.report_events()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.status := 'open';
    NEW.created_at := now();
    PERFORM public.write_audit('REPORT_CREATED', 'warning', NEW.reporter_id::text,
      jsonb_build_object('reportId', NEW.id, 'targetType', NEW.target_type, 'target', NEW.target_label, 'category', NEW.category));
  ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NEW.status IN ('resolved', 'dismissed') THEN
      NEW.resolved_at := COALESCE(NEW.resolved_at, now());
      NEW.resolved_by := COALESCE(NEW.resolved_by, auth.uid());
    END IF;
    PERFORM public.write_audit('REPORT_' || upper(NEW.status), 'security', COALESCE(auth.uid()::text, 'system'),
      jsonb_build_object('reportId', NEW.id, 'notes', NEW.admin_notes));
    PERFORM public.notify_user(NEW.reporter_id, 'Actualización de tu reporte',
      format('Tu reporte sobre "%s" quedó en estado: %s.', NEW.target_label,
        CASE NEW.status WHEN 'reviewing' THEN 'en revisión' WHEN 'resolved' THEN 'resuelto' WHEN 'dismissed' THEN 'desestimado' ELSE NEW.status END),
      'info', NULL);
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.admin_set_user_suspension(p_user_id UUID, p_suspend BOOLEAN, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev TEXT;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo un administrador puede suspender cuentas';
  END IF;
  IF p_user_id = auth.uid() THEN
    RAISE EXCEPTION 'No puedes suspender tu propia cuenta';
  END IF;

  UPDATE public.profiles
  SET is_suspended = p_suspend,
      suspended_reason = CASE WHEN p_suspend THEN left(NULLIF(trim(p_reason), ''), 1000) END
  WHERE id = p_user_id;

  IF p_suspend THEN
    -- Las publicaciones del usuario suspendido se pausan.
    v_prev := public.begin_trusted();
    UPDATE public.spaces SET status = 'paused' WHERE owner_id = p_user_id AND status = 'active';
    PERFORM public.end_trusted(v_prev);
  END IF;

  PERFORM public.write_audit(CASE WHEN p_suspend THEN 'ADMIN_USER_SUSPENDED' ELSE 'ADMIN_USER_REACTIVATED' END,
    'critical', auth.uid()::text, jsonb_build_object('targetUserId', p_user_id, 'reason', p_reason));
  PERFORM public.notify_user(p_user_id,
    CASE WHEN p_suspend THEN 'Cuenta suspendida' ELSE 'Cuenta reactivada' END,
    CASE WHEN p_suspend THEN 'Tu cuenta fue suspendida por administración. Motivo: ' || COALESCE(p_reason, 'no informado') || '. Escríbenos desde Ayuda y soporte.'
         ELSE 'Tu cuenta fue reactivada. Ya puedes volver a operar en Spotly.'
              || COALESCE(' Mensaje de administración: ' || NULLIF(trim(p_reason), ''), '') END,
    CASE WHEN p_suspend THEN 'error' ELSE 'success' END, '/support');
END;
$$;

-- ---------- Auditoría de eventos de negocio (RF-33) ----------
CREATE FUNCTION public.audit_entity_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_actor TEXT := COALESCE(auth.uid()::text, 'system');
BEGIN
  IF TG_TABLE_NAME = 'spaces' THEN
    IF TG_OP = 'INSERT' THEN
      PERFORM public.write_audit('SPACE_PUBLISHED', 'info', v_actor,
        jsonb_build_object('spaceId', NEW.id, 'title', NEW.title, 'status', NEW.status));
    ELSIF TG_OP = 'DELETE' THEN
      PERFORM public.write_audit('SPACE_DELETED', 'warning', v_actor,
        jsonb_build_object('spaceId', OLD.id, 'title', OLD.title));
      RETURN OLD;
    ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
      PERFORM public.write_audit('SPACE_STATUS_CHANGED', 'info', v_actor,
        jsonb_build_object('spaceId', NEW.id, 'from', OLD.status, 'to', NEW.status));
    ELSIF NEW.price_per_day IS DISTINCT FROM OLD.price_per_day
       OR NEW.price_per_hour IS DISTINCT FROM OLD.price_per_hour
       OR NEW.price_per_month IS DISTINCT FROM OLD.price_per_month THEN
      PERFORM public.write_audit('SPACE_PRICES_CHANGED', 'info', v_actor,
        jsonb_build_object('spaceId', NEW.id));
    END IF;
  ELSIF TG_TABLE_NAME = 'disputes' THEN
    IF TG_OP = 'INSERT' THEN
      PERFORM public.write_audit('DISPUTE_OPENED', 'warning', v_actor,
        jsonb_build_object('disputeId', NEW.id, 'reservationId', NEW.reservation_id));
    ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
      PERFORM public.write_audit('DISPUTE_STATUS_CHANGED', 'security', v_actor,
        jsonb_build_object('disputeId', NEW.id, 'from', OLD.status, 'to', NEW.status));
    END IF;
  ELSIF TG_TABLE_NAME = 'profiles' THEN
    IF NEW.role IS DISTINCT FROM OLD.role OR NEW.owner_terms_accepted IS DISTINCT FROM OLD.owner_terms_accepted THEN
      PERFORM public.write_audit('ROLE_CHANGED', 'security', v_actor,
        jsonb_build_object('targetUserId', NEW.id, 'from', OLD.role, 'to', NEW.role,
                           'ownerTermsAccepted', NEW.owner_terms_accepted));
    END IF;
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

-- ---------- Tablero de KPI (Capítulo XI) ----------
CREATE FUNCTION public.admin_kpis(p_days INTEGER DEFAULT 30)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c_hours_per_day CONSTANT NUMERIC := 12; -- horario operativo publicado (08:00–20:00)
  v_days INTEGER := LEAST(GREATEST(COALESCE(p_days, 30), 1), 3650);
  v_from TIMESTAMPTZ;
  v_prev_from TIMESTAMPTZ;
  v_active_spaces INTEGER;
  v_booked_hours NUMERIC;
  v_prev_booked_hours NUMERIC;
  v_occupancy NUMERIC;
  v_prev_occupancy NUMERIC;
  v_confirm_minutes NUMERIC;
  v_overbooking INTEGER;
  v_views INTEGER;
  v_conversions INTEGER;
  v_confirmed INTEGER;
  v_with_contract INTEGER;
  v_kyc_hours NUMERIC;
  v_created INTEGER;
  v_cancelled INTEGER;
  v_rating NUMERIC;
  v_reviews INTEGER;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;

  v_from := now() - make_interval(days => v_days);
  v_prev_from := now() - make_interval(days => v_days * 2);

  SELECT count(*) INTO v_active_spaces FROM public.spaces WHERE status = 'active';

  SELECT COALESCE(sum(CASE
           WHEN hour_start IS NOT NULL AND hour_end IS NOT NULL THEN (hour_end - hour_start) * ((end_date - start_date) + 1)
           ELSE ((end_date - start_date) + 1) * c_hours_per_day END), 0)
    INTO v_booked_hours
  FROM public.reservations
  WHERE status IN ('confirmed', 'completed') AND created_at >= v_from;

  SELECT COALESCE(sum(CASE
           WHEN hour_start IS NOT NULL AND hour_end IS NOT NULL THEN (hour_end - hour_start) * ((end_date - start_date) + 1)
           ELSE ((end_date - start_date) + 1) * c_hours_per_day END), 0)
    INTO v_prev_booked_hours
  FROM public.reservations
  WHERE status IN ('confirmed', 'completed') AND created_at >= v_prev_from AND created_at < v_from;

  v_occupancy := CASE WHEN v_active_spaces > 0
    THEN round(100 * v_booked_hours / (v_active_spaces * v_days * c_hours_per_day), 1) END;
  v_prev_occupancy := CASE WHEN v_active_spaces > 0
    THEN round(100 * v_prev_booked_hours / (v_active_spaces * v_days * c_hours_per_day), 1) END;

  SELECT round(avg(EXTRACT(EPOCH FROM (confirmed_at - created_at)) / 60.0)::numeric, 1)
    INTO v_confirm_minutes
  FROM public.reservations
  WHERE confirmed_at IS NOT NULL AND confirmed_at >= v_from;

  SELECT count(*) INTO v_overbooking
  FROM public.reservations a
  JOIN public.reservations b
    ON a.space_id = b.space_id AND a.id < b.id AND a.booking_period && b.booking_period
  WHERE a.status IN ('pending', 'confirmed') AND b.status IN ('pending', 'confirmed');

  SELECT count(*) INTO v_views FROM public.space_views WHERE created_at >= v_from;
  SELECT count(*) INTO v_conversions FROM public.reservations
  WHERE created_at >= v_from AND status IN ('confirmed', 'completed');

  SELECT count(*) INTO v_confirmed FROM public.reservations
  WHERE status IN ('confirmed', 'completed') AND created_at >= v_from;
  SELECT count(DISTINCT r.id) INTO v_with_contract
  FROM public.reservations r
  JOIN public.contracts c ON c.reservation_id = r.id
  WHERE r.status IN ('confirmed', 'completed') AND r.created_at >= v_from
    AND c.contract_hash IS NOT NULL AND c.signature_image IS NOT NULL;

  SELECT round(avg(EXTRACT(EPOCH FROM (resolved_at - submitted_at)) / 3600.0)::numeric, 1)
    INTO v_kyc_hours
  FROM public.kyc_verifications
  WHERE resolved_at IS NOT NULL AND resolved_at >= v_from;

  SELECT count(*), count(*) FILTER (WHERE status = 'cancelled' AND COALESCE(payment_status, '') <> 'failed')
    INTO v_created, v_cancelled
  FROM public.reservations
  WHERE created_at >= v_from AND payment_status <> 'failed';

  SELECT round(avg(rating)::numeric, 2), count(*) INTO v_rating, v_reviews FROM public.reviews;

  RETURN jsonb_build_object(
    'period_days', v_days,
    'generated_at', now(),
    'kpi01_occupancy_pct', v_occupancy,
    'kpi01_prev_occupancy_pct', v_prev_occupancy,
    'kpi01_variation_pct', CASE WHEN COALESCE(v_prev_occupancy, 0) > 0
      THEN round(100 * (v_occupancy - v_prev_occupancy) / v_prev_occupancy, 1) END,
    'kpi02_confirmation_minutes', v_confirm_minutes,
    'kpi03_overbooking_count', v_overbooking,
    'kpi04_conversion_pct', CASE WHEN v_views > 0 THEN round(100.0 * v_conversions / v_views, 2) END,
    'kpi04_views', v_views,
    'kpi04_conversions', v_conversions,
    'kpi05_contract_pct', CASE WHEN v_confirmed > 0 THEN round(100.0 * v_with_contract / v_confirmed, 1) END,
    'kpi05_confirmed', v_confirmed,
    'kpi06_kyc_review_hours', v_kyc_hours,
    'kpi07_cancellation_pct', CASE WHEN v_created > 0 THEN round(100.0 * v_cancelled / v_created, 1) END,
    'kpi07_created', v_created,
    'kpi08_avg_rating', v_rating,
    'kpi08_reviews', v_reviews
  );
END;
$$;

-- ==============================================================================
-- 7. DISPARADORES (TRIGGERS)
-- ==============================================================================
-- Supabase Auth -> perfiles
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();
CREATE TRIGGER on_auth_user_updated
  AFTER UPDATE OF raw_user_meta_data, email ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- profiles
CREATE TRIGGER guard_profiles_privileged_fields
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile_privileged_fields();
CREATE TRIGGER guard_profiles_suspension
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile_suspension();
CREATE TRIGGER set_profiles_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();
CREATE TRIGGER track_profiles_kyc_status
  AFTER UPDATE OF verification_status ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.track_kyc_status();
CREATE TRIGGER audit_profiles_changes
  AFTER UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.audit_entity_changes();

-- spaces
CREATE TRIGGER guard_spaces_write
  BEFORE INSERT OR UPDATE ON public.spaces
  FOR EACH ROW EXECUTE FUNCTION public.guard_space_write();
CREATE TRIGGER set_spaces_updated_at
  BEFORE UPDATE ON public.spaces
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();
CREATE TRIGGER audit_spaces_changes
  AFTER INSERT OR UPDATE OR DELETE ON public.spaces
  FOR EACH ROW EXECUTE FUNCTION public.audit_entity_changes();
CREATE TRIGGER guard_spaces_delete
  BEFORE DELETE ON public.spaces
  FOR EACH ROW EXECUTE FUNCTION public.guard_space_delete();

-- space_blocks
CREATE TRIGGER guard_space_blocks_write
  BEFORE INSERT OR UPDATE ON public.space_blocks
  FOR EACH ROW EXECUTE FUNCTION public.guard_space_block();

-- visit_requests
CREATE TRIGGER guard_visit_requests_write
  BEFORE INSERT OR UPDATE ON public.visit_requests
  FOR EACH ROW EXECUTE FUNCTION public.guard_visit_write();
CREATE TRIGGER visit_requests_events
  AFTER INSERT ON public.visit_requests
  FOR EACH ROW EXECUTE FUNCTION public.visit_events();

-- space_views
CREATE TRIGGER space_views_dedupe
  BEFORE INSERT ON public.space_views
  FOR EACH ROW EXECUTE FUNCTION public.dedupe_space_view();

-- owner_payouts / payment_refunds / support_tickets
CREATE TRIGGER set_owner_payouts_updated_at
  BEFORE UPDATE ON public.owner_payouts
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();
CREATE TRIGGER set_payment_refunds_updated_at
  BEFORE UPDATE ON public.payment_refunds
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();
CREATE TRIGGER guard_support_tickets_write
  BEFORE INSERT OR UPDATE ON public.support_tickets
  FOR EACH ROW EXECUTE FUNCTION public.guard_support_ticket();
CREATE TRIGGER set_support_tickets_updated_at
  BEFORE UPDATE ON public.support_tickets
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();

-- user_consents (solo adición)
CREATE TRIGGER user_consents_set_request_metadata
  BEFORE INSERT ON public.user_consents
  FOR EACH ROW EXECUTE FUNCTION public.consents_before_insert();
CREATE TRIGGER user_consents_no_update_delete
  BEFORE UPDATE OR DELETE ON public.user_consents
  FOR EACH ROW EXECUTE FUNCTION public.contracts_immutable();

-- reservations
CREATE TRIGGER guard_reservations_insert
  BEFORE INSERT ON public.reservations
  FOR EACH ROW EXECUTE FUNCTION public.guard_reservation_insert();
CREATE TRIGGER guard_reservations_update
  BEFORE UPDATE ON public.reservations
  FOR EACH ROW EXECUTE FUNCTION public.guard_reservation_update();
CREATE TRIGGER set_reservations_updated_at
  BEFORE UPDATE ON public.reservations
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();
CREATE TRIGGER reservations_events
  AFTER INSERT OR UPDATE ON public.reservations
  FOR EACH ROW EXECUTE FUNCTION public.reservation_events();

-- contracts
CREATE TRIGGER contracts_set_request_metadata
  BEFORE INSERT ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.contracts_before_insert();
CREATE TRIGGER contracts_no_update_delete
  BEFORE UPDATE OR DELETE ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.contracts_immutable();
CREATE TRIGGER contracts_events
  AFTER INSERT ON public.contracts
  FOR EACH ROW EXECUTE FUNCTION public.contract_events();

-- audit_logs
CREATE TRIGGER audit_logs_set_request_metadata
  BEFORE INSERT ON public.audit_logs
  FOR EACH ROW EXECUTE FUNCTION public.audit_logs_before_insert();
CREATE TRIGGER audit_logs_no_update_delete
  BEFORE UPDATE OR DELETE ON public.audit_logs
  FOR EACH ROW EXECUTE FUNCTION public.audit_logs_append_only();

-- disputes
CREATE TRIGGER guard_disputes_write
  BEFORE INSERT OR UPDATE ON public.disputes
  FOR EACH ROW EXECUTE FUNCTION public.guard_dispute_write();
CREATE TRIGGER audit_disputes_changes
  AFTER INSERT OR UPDATE ON public.disputes
  FOR EACH ROW EXECUTE FUNCTION public.audit_entity_changes();

-- payments
CREATE TRIGGER set_payments_updated_at
  BEFORE UPDATE ON public.payments
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();
CREATE TRIGGER payments_events
  AFTER INSERT OR UPDATE ON public.payments
  FOR EACH ROW EXECUTE FUNCTION public.payment_events();

-- wallet_cards
CREATE TRIGGER set_wallet_cards_updated_at
  BEFORE UPDATE ON public.wallet_cards
  FOR EACH ROW EXECUTE FUNCTION public.set_current_timestamp_updated_at();

-- reviews
CREATE TRIGGER guard_reviews_insert
  BEFORE INSERT ON public.reviews
  FOR EACH ROW EXECUTE FUNCTION public.guard_review_insert();
CREATE TRIGGER guard_reviews_update
  BEFORE UPDATE ON public.reviews
  FOR EACH ROW EXECUTE FUNCTION public.guard_review_update();
CREATE TRIGGER reviews_refresh_rating
  AFTER INSERT OR UPDATE OF rating OR DELETE ON public.reviews
  FOR EACH ROW EXECUTE FUNCTION public.refresh_space_rating();

-- user_reports
CREATE TRIGGER user_reports_events
  BEFORE INSERT OR UPDATE ON public.user_reports
  FOR EACH ROW EXECUTE FUNCTION public.report_events();

-- ==============================================================================
-- Comisiones, liquidaciones, reporte financiero y bitácora encadenada (2026-11-11)
-- ==============================================================================
-- Modelo de cobro:
--   · Arrendatario: cargo de servicio del 5 % sobre el arriendo (platform_fee_clp).
--   · Anfitrión: comisión del 10 % (5 % en arriendos mensuales) que se descuenta
--     de su liquidación. Queda en 0 % durante la etapa de lanzamiento y en sus
--     primeras reservas (bienvenida). La tasa se congela al crear la reserva.
--   · Los códigos de descuento los paga Spotly: el anfitrión recibe lo mismo.

-- ---------- Configuración de comisiones (una sola fila) ----------
CREATE TABLE IF NOT EXISTS public.platform_settings (
  id BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),
  owner_commission_rate NUMERIC(5,4) NOT NULL DEFAULT 0.10
    CHECK (owner_commission_rate BETWEEN 0 AND 0.30),
  owner_commission_rate_monthly NUMERIC(5,4) NOT NULL DEFAULT 0.10
    CHECK (owner_commission_rate_monthly BETWEEN 0 AND 0.30),
  -- Columnas heredadas (ya no se usan: no hay etapa sin comisión).
  launch_ends_on DATE NOT NULL DEFAULT DATE '2000-01-01',
  owner_free_bookings INTEGER NOT NULL DEFAULT 0 CHECK (owner_free_bookings BETWEEN 0 AND 50),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID
);
COMMENT ON TABLE public.platform_settings IS 'Comisiones vigentes de la plataforma (una fila)';
INSERT INTO public.platform_settings (id) VALUES (true) ON CONFLICT (id) DO NOTHING;
ALTER TABLE public.platform_settings ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Comisiones visibles para todos" ON public.platform_settings;
CREATE POLICY "Comisiones visibles para todos"
  ON public.platform_settings FOR SELECT TO anon, authenticated USING (true);
REVOKE ALL ON public.platform_settings FROM anon, authenticated;
GRANT SELECT ON public.platform_settings TO anon, authenticated;

-- ---------- Columnas nuevas ----------
ALTER TABLE public.reservations
  ADD COLUMN IF NOT EXISTS owner_commission_rate NUMERIC(5,4) NOT NULL DEFAULT 0
    CHECK (owner_commission_rate BETWEEN 0 AND 0.30),
  ADD COLUMN IF NOT EXISTS owner_commission_clp NUMERIC(12,0) NOT NULL DEFAULT 0
    CHECK (owner_commission_clp >= 0),
  ADD COLUMN IF NOT EXISTS owner_commission_reason TEXT
    CHECK (owner_commission_reason IS NULL OR length(owner_commission_reason) <= 40);
ALTER TABLE public.owner_payouts
  ADD COLUMN IF NOT EXISTS owner_commission_clp NUMERIC(12,0) NOT NULL DEFAULT 0
    CHECK (owner_commission_clp >= 0);
ALTER TABLE public.spaces
  ADD COLUMN IF NOT EXISTS is_furnished BOOLEAN NOT NULL DEFAULT false;
COMMENT ON COLUMN public.spaces.is_furnished IS
  'Amoblado o equipado: su arriendo puede estar afecto a IVA (lo declara el anfitrión)';
ALTER TABLE public.spaces
  ADD COLUMN IF NOT EXISTS avaluo_fiscal_clp NUMERIC(14,0)
    CHECK (avaluo_fiscal_clp IS NULL OR avaluo_fiscal_clp >= 0);
COMMENT ON COLUMN public.spaces.avaluo_fiscal_clp IS
  'Avalúo fiscal vigente (opcional). Con él el comprobante estima el IVA del arriendo amoblado: base = renta neta − proporción del 11 % anual del avalúo (art. 17 DL 825)';

-- ---------- Tasa de comisión del anfitrión ----------
CREATE OR REPLACE FUNCTION public.owner_commission_terms(p_owner UUID, p_price_unit TEXT)
RETURNS TABLE (rate NUMERIC, reason TEXT)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  s public.platform_settings;
BEGIN
  SELECT * INTO s FROM public.platform_settings WHERE id;
  IF NOT FOUND THEN
    rate := 0.10; reason := 'estandar'; RETURN NEXT; RETURN;
  END IF;
  -- Sin etapa de lanzamiento ni reservas de bienvenida: el propietario paga
  -- la comisión estándar desde su primera reserva.
  -- Una sola tasa para el propietario (10 %), también en arriendos mensuales.
  rate := s.owner_commission_rate; reason := 'estandar';
  RETURN NEXT;
END;
$$;

-- La tasa se fija al crear la reserva y no cambia después (ni por el cliente
-- ni por cambios posteriores de configuración).
CREATE OR REPLACE FUNCTION public.reservations_owner_commission()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v RECORD;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT * INTO v FROM public.owner_commission_terms(NEW.owner_id, COALESCE(NEW.price_unit, 'day'));
    NEW.owner_commission_rate := v.rate;
    NEW.owner_commission_reason := v.reason;
    -- 10 % del arriendo neto (sin el IVA del arriendo) + 19 % de IVA sobre la comisión.
    NEW.owner_commission_clp := round(round((COALESCE(NEW.subtotal_clp, 0) - COALESCE(NEW.rent_iva_clp, 0)) * v.rate) * 1.19);
  ELSE
    NEW.owner_commission_rate := OLD.owner_commission_rate;
    NEW.owner_commission_reason := OLD.owner_commission_reason;
    NEW.owner_commission_clp := OLD.owner_commission_clp;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS reservations_owner_commission ON public.reservations;
CREATE TRIGGER reservations_owner_commission
  BEFORE INSERT OR UPDATE ON public.reservations
  FOR EACH ROW EXECUTE FUNCTION public.reservations_owner_commission();

-- ---------- Finalización automática y liquidación ----------
-- Una reserva confirmada cuyo período terminó pasa a 'completed'. Eso genera la
-- liquidación del anfitrión (reservation_events) y, si había garantía y no hay
-- reclamo abierto, pide su devolución al arrendatario.
CREATE OR REPLACE FUNCTION public.complete_finished_reservations(p_user UUID DEFAULT NULL)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev TEXT;
  v_count INTEGER;
  v_hour INTEGER := extract(hour FROM (now() AT TIME ZONE 'America/Santiago'))::int;
BEGIN
  v_prev := public.begin_trusted();
  UPDATE public.reservations r
  SET status = 'completed',
      payment_status = CASE
        WHEN r.security_deposit_clp > 0 AND r.payment_status = 'paid'
             AND COALESCE(r.dispute_status, 'none') IN ('none', 'resolved')
          THEN 'refund_pending' ELSE r.payment_status END,
      refund_amount_clp = CASE
        WHEN r.security_deposit_clp > 0 AND r.payment_status = 'paid'
             AND COALESCE(r.dispute_status, 'none') IN ('none', 'resolved')
          THEN r.security_deposit_clp ELSE r.refund_amount_clp END
  WHERE r.status = 'confirmed'
    AND (p_user IS NULL OR r.owner_id = p_user OR r.tenant_id = p_user)
    AND (r.end_date < public.chile_today()
         OR (r.end_date = public.chile_today() AND r.hour_end IS NOT NULL AND r.hour_end <= v_hour));
  GET DIAGNOSTICS v_count = ROW_COUNT;
  PERFORM public.end_trusted(v_prev);
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_my_finished_reservations()
RETURNS INTEGER
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN auth.uid() IS NULL THEN 0 ELSE public.complete_finished_reservations(auth.uid()) END;
$$;

-- Liquidaciones: se audita su creación y cada cambio de estado.
CREATE OR REPLACE FUNCTION public.owner_payout_events()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.write_audit('PAYOUT_CREATED', 'info', NEW.owner_id::text,
      jsonb_build_object('payoutId', NEW.id, 'reservationId', NEW.reservation_id,
                         'grossClp', NEW.gross_clp, 'ownerCommissionClp', NEW.owner_commission_clp,
                         'amountClp', NEW.amount_clp, 'status', NEW.status));
    PERFORM public.notify_user(NEW.owner_id, 'Liquidación generada',
      CASE WHEN NEW.status = 'on_hold'
        THEN format('Tu arriendo terminó. Te corresponden $%s CLP; quedan retenidos hasta que se resuelva el reclamo.',
               to_char(NEW.amount_clp, 'FM999G999G999'))
        ELSE format('Tu arriendo terminó. Te corresponden $%s CLP (arriendo $%s menos comisión $%s). Se depositan el martes %s.',
               to_char(NEW.amount_clp, 'FM999G999G999'), to_char(NEW.gross_clp, 'FM999G999G999'),
               to_char(NEW.owner_commission_clp, 'FM999G999G999'), to_char(NEW.scheduled_for, 'DD-MM-YYYY'))
      END,
      'success', '/owner');
  ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
    PERFORM public.write_audit('PAYOUT_' || upper(NEW.status), 'security',
      COALESCE(auth.uid()::text, 'system'),
      jsonb_build_object('payoutId', NEW.id, 'reservationId', NEW.reservation_id, 'ownerId', NEW.owner_id,
                         'from', OLD.status, 'to', NEW.status, 'amountClp', NEW.amount_clp,
                         'transferReference', NEW.transfer_reference));
    IF NEW.status = 'paid' AND COALESCE(current_setting('spotly.payout_batch', true), '') <> 'on' THEN
      PERFORM public.notify_user(NEW.owner_id, 'Transferencia enviada',
        format('Te transferimos $%s CLP. Referencia: %s.', to_char(NEW.amount_clp, 'FM999G999G999'),
               COALESCE(NEW.transfer_reference, 'sin referencia')),
        'success', '/owner');
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS owner_payout_events ON public.owner_payouts;
CREATE TRIGGER owner_payout_events
  AFTER INSERT OR UPDATE ON public.owner_payouts
  FOR EACH ROW EXECUTE FUNCTION public.owner_payout_events();

CREATE OR REPLACE FUNCTION public.admin_mark_payout_paid(p_payout_id TEXT, p_reference TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  IF COALESCE(length(trim(p_reference)), 0) < 3 THEN
    RAISE EXCEPTION 'Indica el número o referencia de la transferencia';
  END IF;
  UPDATE public.owner_payouts
  SET status = 'paid', transfer_reference = left(trim(p_reference), 200), paid_at = now()
  WHERE id = p_payout_id AND status IN ('pending', 'on_hold');
  IF NOT FOUND THEN
    RAISE EXCEPTION 'La liquidación no existe o ya fue pagada';
  END IF;
END;
$$;

-- ---------- Cambiar comisiones (solo admin, auditado) ----------
CREATE OR REPLACE FUNCTION public.admin_update_platform_settings(
  p_owner_commission_rate NUMERIC,
  p_owner_commission_rate_monthly NUMERIC,
  p_launch_ends_on DATE,
  p_owner_free_bookings INTEGER
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_before public.platform_settings;
  v_after public.platform_settings;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  SELECT * INTO v_before FROM public.platform_settings WHERE id;
  UPDATE public.platform_settings
  SET owner_commission_rate = p_owner_commission_rate,
      owner_commission_rate_monthly = p_owner_commission_rate,
      launch_ends_on = p_launch_ends_on,
      owner_free_bookings = p_owner_free_bookings,
      updated_at = now(),
      updated_by = auth.uid()
  WHERE id
  RETURNING * INTO v_after;
  PERFORM public.write_audit('PLATFORM_SETTINGS_CHANGED', 'critical', auth.uid()::text,
    jsonb_build_object('before', to_jsonb(v_before) - 'id', 'after', to_jsonb(v_after) - 'id'));
END;
$$;

-- ---------- Reporte financiero de la plataforma ----------
-- Una fila por reserva pagada. La fecha es la del pago autorizado por Transbank.
--   ingreso Spotly = cargo al arrendatario + comisión al anfitrión − descuento
--                    (reservas vigentes o finalizadas)
--                  = lo que no se devolvió (canceladas o rechazadas)
CREATE OR REPLACE FUNCTION public.platform_ledger(p_from DATE, p_to DATE)
RETURNS TABLE (
  reservation_id TEXT, paid_at TIMESTAMPTZ, space_id TEXT, space_title TEXT,
  tenant_name TEXT, owner_id UUID, owner_name TEXT, status TEXT, payment_status TEXT,
  collected_clp NUMERIC, subtotal_clp NUMERIC, deposit_clp NUMERIC, tenant_fee_clp NUMERIC,
  owner_commission_rate NUMERIC, owner_commission_reason TEXT, owner_commission_clp NUMERIC,
  discount_clp NUMERIC, cancellation_fee_clp NUMERIC, platform_revenue_clp NUMERIC,
  owner_net_clp NUMERIC, refunded_clp NUMERIC, refund_pending_clp NUMERIC, payout_status TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH pay AS (
    SELECT DISTINCT ON (p.reservation_id)
      p.reservation_id,
      COALESCE(p.committed_at, p.transaction_date, p.created_at) AS paid_at,
      p.amount_clp,
      p.refunded_amount_clp
    FROM public.payments p
    WHERE p.status IN ('authorized', 'refunded', 'partially_refunded')
    ORDER BY p.reservation_id, p.created_at DESC
  ), base AS (
    SELECT r.*, pay.paid_at AS charged_at, pay.amount_clp AS collected, pay.refunded_amount_clp AS refunded,
           (r.status IN ('pending', 'confirmed', 'completed')) AS live
    FROM public.reservations r
    JOIN pay ON pay.reservation_id = r.id
    WHERE (pay.paid_at AT TIME ZONE 'America/Santiago')::date BETWEEN p_from AND p_to
  )
  SELECT
    b.id, b.charged_at, b.space_id, b.space_title, b.tenant_name, b.owner_id, b.owner_name,
    b.status, b.payment_status, b.collected, b.subtotal_clp, b.security_deposit_clp,
    CASE WHEN b.live THEN b.platform_fee_clp ELSE 0 END,
    b.owner_commission_rate, b.owner_commission_reason,
    CASE WHEN b.live THEN b.owner_commission_clp ELSE 0 END,
    CASE WHEN b.live THEN b.discount_clp ELSE 0 END,
    CASE WHEN b.live THEN 0 ELSE GREATEST(b.total_clp - COALESCE(b.refund_amount_clp, b.total_clp), 0) END,
    CASE WHEN b.live THEN b.platform_fee_clp + b.owner_commission_clp - b.discount_clp
         ELSE GREATEST(b.total_clp - COALESCE(b.refund_amount_clp, b.total_clp), 0) END,
    CASE WHEN b.status IN ('confirmed', 'completed') THEN b.subtotal_clp - b.owner_commission_clp ELSE 0 END,
    COALESCE(b.refunded, 0),
    CASE WHEN b.payment_status = 'refund_pending' THEN COALESCE(b.refund_amount_clp, 0) ELSE 0 END,
    (SELECT op.status FROM public.owner_payouts op WHERE op.reservation_id = b.id)
  FROM base b
$$;
REVOKE ALL ON FUNCTION public.platform_ledger(DATE, DATE) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_finance_report(p_from DATE, p_to DATE)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_totals JSONB;
  v_monthly JSONB;
  v_spaces JSONB;
  v_rows JSONB;
  v_payouts JSONB;
  v_settings JSONB;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN
    RAISE EXCEPTION 'Rango de fechas inválido';
  END IF;

  SELECT jsonb_build_object(
    'reservations', count(*),
    'collectedClp', COALESCE(sum(collected_clp), 0),
    'refundedClp', COALESCE(sum(refunded_clp), 0),
    'refundPendingClp', COALESCE(sum(refund_pending_clp), 0),
    'tenantFeesClp', COALESCE(sum(tenant_fee_clp) FILTER (WHERE status <> 'pending'), 0),
    'ownerCommissionsClp', COALESCE(sum(owner_commission_clp) FILTER (WHERE status <> 'pending'), 0),
    'discountsClp', COALESCE(sum(discount_clp) FILTER (WHERE status <> 'pending'), 0),
    'cancellationFeesClp', COALESCE(sum(cancellation_fee_clp), 0),
    'platformRevenueClp', COALESCE(sum(platform_revenue_clp) FILTER (WHERE status <> 'pending'), 0),
    'pendingRevenueClp', COALESCE(sum(platform_revenue_clp) FILTER (WHERE status = 'pending'), 0),
    'ownerNetClp', COALESCE(sum(owner_net_clp), 0),
    'gmvClp', COALESCE(sum(subtotal_clp) FILTER (WHERE status IN ('confirmed', 'completed')), 0),
    'depositsHeldClp', COALESCE(sum(deposit_clp) FILTER (
       WHERE status IN ('pending', 'confirmed') AND payment_status = 'paid'), 0),
    'cancelledCount', count(*) FILTER (WHERE status IN ('cancelled', 'rejected')),
    'completedCount', count(*) FILTER (WHERE status = 'completed')
  ) INTO v_totals
  FROM public.platform_ledger(p_from, p_to);

  SELECT COALESCE(jsonb_agg(m ORDER BY m->>'month'), '[]'::jsonb) INTO v_monthly
  FROM (
    SELECT jsonb_build_object(
      'month', to_char(paid_at AT TIME ZONE 'America/Santiago', 'YYYY-MM'),
      'tenantFeesClp', COALESCE(sum(tenant_fee_clp) FILTER (WHERE status <> 'pending'), 0),
      'ownerCommissionsClp', COALESCE(sum(owner_commission_clp) FILTER (WHERE status <> 'pending'), 0),
      'discountsClp', COALESCE(sum(discount_clp) FILTER (WHERE status <> 'pending'), 0),
      'cancellationFeesClp', COALESCE(sum(cancellation_fee_clp), 0),
      'platformRevenueClp', COALESCE(sum(platform_revenue_clp) FILTER (WHERE status <> 'pending'), 0),
      'collectedClp', COALESCE(sum(collected_clp), 0),
      'reservations', count(*)
    ) AS m
    FROM public.platform_ledger(p_from, p_to)
    GROUP BY to_char(paid_at AT TIME ZONE 'America/Santiago', 'YYYY-MM')
  ) s;

  SELECT COALESCE(jsonb_agg(x ORDER BY (x->>'platformRevenueClp')::numeric DESC), '[]'::jsonb) INTO v_spaces
  FROM (
    SELECT jsonb_build_object(
      'spaceId', space_id, 'spaceTitle', max(space_title), 'ownerName', max(owner_name),
      'reservations', count(*),
      'platformRevenueClp', COALESCE(sum(platform_revenue_clp) FILTER (WHERE status <> 'pending'), 0),
      'ownerNetClp', COALESCE(sum(owner_net_clp), 0)
    ) AS x
    FROM public.platform_ledger(p_from, p_to)
    GROUP BY space_id
    ORDER BY COALESCE(sum(platform_revenue_clp) FILTER (WHERE status <> 'pending'), 0) DESC
    LIMIT 10
  ) s;

  SELECT COALESCE(jsonb_agg(to_jsonb(l) ORDER BY l.paid_at DESC), '[]'::jsonb) INTO v_rows
  FROM (SELECT * FROM public.platform_ledger(p_from, p_to) ORDER BY paid_at DESC LIMIT 500) l;

  SELECT jsonb_build_object(
    'pendingCount', count(*) FILTER (WHERE status IN ('pending', 'on_hold')),
    'pendingClp', COALESCE(sum(amount_clp) FILTER (WHERE status IN ('pending', 'on_hold')), 0),
    'paidClp', COALESCE(sum(amount_clp) FILTER (WHERE status = 'paid'), 0),
    'items', COALESCE(jsonb_agg(jsonb_build_object(
        'id', op.id, 'reservationId', op.reservation_id, 'ownerId', op.owner_id,
        'ownerName', pr.full_name, 'grossClp', op.gross_clp,
        'ownerCommissionClp', op.owner_commission_clp, 'amountClp', op.amount_clp,
        'status', op.status, 'transferReference', op.transfer_reference,
        'paidAt', op.paid_at, 'createdAt', op.created_at)
      ORDER BY op.created_at DESC) FILTER (WHERE op.status IN ('pending', 'on_hold')), '[]'::jsonb)
  ) INTO v_payouts
  FROM public.owner_payouts op
  LEFT JOIN public.profiles pr ON pr.id = op.owner_id;

  SELECT to_jsonb(s) - 'id' INTO v_settings FROM public.platform_settings s WHERE id;

  RETURN jsonb_build_object('from', p_from, 'to', p_to, 'totals', v_totals, 'monthly', v_monthly,
                            'topSpaces', v_spaces, 'rows', v_rows, 'payouts', v_payouts,
                            'settings', v_settings, 'generatedAt', now());
END;
$$;

-- ---------- Bitácora de auditoría encadenada (a prueba de alteraciones) ----------
-- Cada registro guarda el SHA-256 de su contenido más el hash del registro
-- anterior. Si alguien modifica o borra una fila directamente en la base, la
-- cadena deja de cuadrar y admin_verify_audit_chain() lo detecta.
CREATE SEQUENCE IF NOT EXISTS public.audit_logs_seq;
ALTER TABLE public.audit_logs
  ADD COLUMN IF NOT EXISTS seq BIGINT,
  ADD COLUMN IF NOT EXISTS prev_hash TEXT,
  ADD COLUMN IF NOT EXISTS row_hash TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS idx_audit_logs_seq ON public.audit_logs (seq);

CREATE OR REPLACE FUNCTION public.audit_row_hash(
  p_prev TEXT, p_id TEXT, p_seq BIGINT, p_ts TIMESTAMPTZ, p_action TEXT, p_user_id TEXT,
  p_user_email TEXT, p_user_role TEXT, p_severity TEXT, p_ip TEXT, p_details JSONB
)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT encode(sha256(convert_to(concat_ws('|',
    COALESCE(p_prev, 'GENESIS'), p_id, p_seq::text,
    to_char(p_ts AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US'),
    p_action, p_user_id, p_user_email, p_user_role, p_severity,
    COALESCE(p_ip, ''), COALESCE(p_details, '{}'::jsonb)::text), 'UTF8')), 'hex');
$$;

CREATE OR REPLACE FUNCTION public.audit_logs_before_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev TEXT;
BEGIN
  -- La fecha la fija la base. La IP la informa el backend (p_ip de write_audit)
  -- o se toma de las cabeceras del request que originó el evento.
  NEW.ip := COALESCE(NEW.ip, public.request_ip(), 'no disponible');
  NEW.user_agent := COALESCE(NEW.user_agent, public.request_user_agent());
  NEW.timestamp := now();
  -- Encadenamiento: un registro a la vez, en orden.
  PERFORM pg_advisory_xact_lock(hashtext('spotly_audit_chain'));
  NEW.seq := nextval('public.audit_logs_seq');
  SELECT row_hash INTO v_prev FROM public.audit_logs WHERE seq IS NOT NULL ORDER BY seq DESC LIMIT 1;
  NEW.prev_hash := v_prev;
  NEW.row_hash := public.audit_row_hash(v_prev, NEW.id, NEW.seq, NEW.timestamp, NEW.action, NEW.user_id,
                                        NEW.user_email, NEW.user_role, NEW.severity, NEW.ip, NEW.details);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_verify_audit_chain()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r RECORD;
  v_prev TEXT := NULL;
  v_count BIGINT := 0;
  v_result JSONB;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  FOR r IN SELECT * FROM public.audit_logs WHERE seq IS NOT NULL ORDER BY seq LOOP
    v_count := v_count + 1;
    IF r.prev_hash IS DISTINCT FROM v_prev
       OR r.row_hash IS DISTINCT FROM public.audit_row_hash(v_prev, r.id, r.seq, r.timestamp, r.action,
            r.user_id, r.user_email, r.user_role, r.severity, r.ip, r.details) THEN
      v_result := jsonb_build_object('ok', false, 'checked', v_count, 'brokenSeq', r.seq,
                                     'brokenId', r.id, 'brokenAt', r.timestamp, 'action', r.action);
      PERFORM public.write_audit('AUDIT_CHAIN_BROKEN', 'critical', auth.uid()::text, v_result);
      RETURN v_result;
    END IF;
    v_prev := r.row_hash;
  END LOOP;
  v_result := jsonb_build_object('ok', true, 'checked', v_count, 'lastHash', v_prev, 'verifiedAt', now());
  PERFORM public.write_audit('AUDIT_CHAIN_VERIFIED', 'security', auth.uid()::text, v_result);
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.audit_category(p_action TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE
    WHEN p_action LIKE 'PAYMENT\_%' OR p_action LIKE 'PAYOUT\_%' OR p_action LIKE 'REFUND\_%'
      OR p_action LIKE 'WALLET\_%' OR p_action LIKE 'DISCOUNT\_%' OR p_action LIKE 'BANK\_%' OR p_action LIKE 'TAX\_%' THEN 'pagos'
    WHEN p_action LIKE 'RESERVATION\_%' OR p_action LIKE 'CONTRACT\_%' OR p_action LIKE 'VISIT\_%' THEN 'reservas'
    WHEN p_action LIKE 'LOGIN\_%' OR p_action LIKE 'USER\_LOGGED\_%' OR p_action LIKE 'PASSWORD\_%'
      OR p_action LIKE 'SIGNUP\_%' OR p_action LIKE 'USER\_REGISTERED%' OR p_action = 'EMAIL_VERIFIED'
      OR p_action = 'ACCOUNT_TEMPORARILY_LOCKED' THEN 'accesos'
    WHEN p_action LIKE 'KYC\_%' THEN 'identidad'
    WHEN p_action LIKE 'SPACE\_%' THEN 'espacios'
    WHEN p_action LIKE 'DISPUTE\_%' OR p_action LIKE 'REPORT\_%' THEN 'reclamos'
    WHEN p_action LIKE 'ADMIN\_%' OR p_action = 'ROLE_CHANGED' OR p_action LIKE 'PLATFORM\_%'
      OR p_action LIKE 'AUDIT\_%' THEN 'administracion'
    ELSE 'otros'
  END;
$$;

CREATE OR REPLACE FUNCTION public.admin_audit_search(
  p_from TIMESTAMPTZ DEFAULT NULL,
  p_to TIMESTAMPTZ DEFAULT NULL,
  p_severity TEXT DEFAULT NULL,
  p_category TEXT DEFAULT NULL,
  p_query TEXT DEFAULT NULL,
  p_limit INTEGER DEFAULT 50,
  p_offset INTEGER DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_from TIMESTAMPTZ := COALESCE(p_from, now() - interval '30 days');
  v_to TIMESTAMPTZ := COALESCE(p_to, now());
  v_q TEXT := NULLIF(trim(COALESCE(p_query, '')), '');
  v_limit INTEGER := LEAST(GREATEST(COALESCE(p_limit, 50), 1), 500);
  v_offset INTEGER := GREATEST(COALESCE(p_offset, 0), 0);
  v_total BIGINT;
  v_rows JSONB;
  v_by_sev JSONB;
  v_by_cat JSONB;
  v_last24 JSONB;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS _audit_hits ON COMMIT DROP AS
    SELECT a.* FROM public.audit_logs a WHERE false;
  TRUNCATE _audit_hits;
  INSERT INTO _audit_hits
  SELECT a.* FROM public.audit_logs a
  WHERE a.timestamp >= v_from AND a.timestamp <= v_to
    AND (p_severity IS NULL OR p_severity = '' OR a.severity = p_severity)
    AND (p_category IS NULL OR p_category = '' OR public.audit_category(a.action) = p_category)
    AND (v_q IS NULL
         OR a.action ILIKE '%' || v_q || '%'
         OR a.user_email ILIKE '%' || v_q || '%'
         OR a.user_id = v_q
         OR a.ip ILIKE '%' || v_q || '%'
         OR a.details::text ILIKE '%' || v_q || '%');

  SELECT count(*) INTO v_total FROM _audit_hits;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', h.id, 'seq', h.seq, 'timestamp', h.timestamp, 'action', h.action,
      'category', public.audit_category(h.action), 'severity', h.severity,
      'userId', h.user_id, 'userEmail', h.user_email, 'userRole', h.user_role,
      'ip', h.ip, 'userAgent', h.user_agent, 'details', h.details,
      'rowHash', h.row_hash, 'prevHash', h.prev_hash)
    ORDER BY h.timestamp DESC, h.seq DESC), '[]'::jsonb) INTO v_rows
  FROM (SELECT * FROM _audit_hits ORDER BY timestamp DESC, seq DESC NULLS LAST LIMIT v_limit OFFSET v_offset) h;

  SELECT COALESCE(jsonb_object_agg(severity, n), '{}'::jsonb) INTO v_by_sev
  FROM (SELECT severity, count(*) AS n FROM _audit_hits GROUP BY severity) s;
  SELECT COALESCE(jsonb_object_agg(cat, n), '{}'::jsonb) INTO v_by_cat
  FROM (SELECT public.audit_category(action) AS cat, count(*) AS n FROM _audit_hits GROUP BY 1) s;

  SELECT jsonb_build_object(
    'events', count(*),
    'critical', count(*) FILTER (WHERE severity = 'critical'),
    'failedLogins', count(*) FILTER (WHERE action = 'LOGIN_FAILED'),
    'lockouts', count(*) FILTER (WHERE action = 'ACCOUNT_TEMPORARILY_LOCKED'),
    'adminActions', count(*) FILTER (WHERE public.audit_category(action) = 'administracion'),
    'payments', count(*) FILTER (WHERE action = 'PAYMENT_AUTHORIZED')
  ) INTO v_last24
  FROM public.audit_logs WHERE timestamp >= now() - interval '24 hours';

  RETURN jsonb_build_object('total', v_total, 'rows', v_rows, 'bySeverity', v_by_sev,
                            'byCategory', v_by_cat, 'last24h', v_last24,
                            'from', v_from, 'to', v_to, 'limit', v_limit, 'offset', v_offset);
END;
$$;

-- ---------- Permisos de las funciones nuevas ----------
REVOKE ALL ON FUNCTION public.owner_commission_terms(UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_finished_reservations(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.complete_my_finished_reservations() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_my_finished_reservations() TO authenticated;
REVOKE ALL ON FUNCTION public.admin_mark_payout_paid(TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_mark_payout_paid(TEXT, TEXT) TO authenticated;          -- valida is_admin()
REVOKE ALL ON FUNCTION public.admin_update_platform_settings(NUMERIC, NUMERIC, DATE, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_platform_settings(NUMERIC, NUMERIC, DATE, INTEGER) TO authenticated;
REVOKE ALL ON FUNCTION public.admin_finance_report(DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_finance_report(DATE, DATE) TO authenticated;            -- valida is_admin()
REVOKE ALL ON FUNCTION public.admin_verify_audit_chain() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_verify_audit_chain() TO authenticated;                  -- valida is_admin()
REVOKE ALL ON FUNCTION public.admin_audit_search(TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT, TEXT, INTEGER, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_audit_search(TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT, TEXT, INTEGER, INTEGER) TO authenticated;


-- ==============================================================================
-- 7c. CUENTAS BANCARIAS, DEPÓSITOS SEMANALES (MARTES) Y REEMBOLSOS POR TRANSFERENCIA
-- ==============================================================================
-- · Cada usuario guarda una cuenta para recibir dinero: el propietario sus
--   depósitos y el arrendatario las devoluciones que no vuelven a la tarjeta.
-- · Retención: lo que gana el propietario queda retenido hasta el martes
--   siguiente a que termina el arriendo; ese día se le deposita todo lo acumulado.
--   Una liquidación retenida por un reclamo espera a que el reclamo se resuelva.
-- · Si una devolución no puede volver a la tarjeta (o el pago no fue con tarjeta),
--   se crea un "reembolso por transferir": se piden los datos bancarios al
--   arrendatario y administración transfiere y registra el comprobante.

-- ---------- Cuentas bancarias ----------
CREATE TABLE IF NOT EXISTS public.bank_accounts (
  user_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  holder_name TEXT NOT NULL CHECK (length(trim(holder_name)) BETWEEN 3 AND 120),
  holder_rut TEXT NOT NULL CHECK (holder_rut ~ '^[0-9]{7,8}[0-9K]$'),
  bank TEXT NOT NULL CHECK (length(trim(bank)) BETWEEN 2 AND 60),
  account_type TEXT NOT NULL CHECK (account_type IN ('corriente', 'vista', 'ahorro', 'cuenta_rut')),
  account_number TEXT NOT NULL CHECK (account_number ~ '^[0-9]{4,20}$'),
  email TEXT CHECK (email IS NULL OR (length(email) <= 254 AND email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.bank_accounts IS 'Cuenta para recibir depósitos (propietario) o devoluciones (arrendatario)';
ALTER TABLE public.bank_accounts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Cuenta bancaria propia o admin" ON public.bank_accounts;
CREATE POLICY "Cuenta bancaria propia o admin"
  ON public.bank_accounts FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());
DROP POLICY IF EXISTS "Crear cuenta bancaria propia" ON public.bank_accounts;
CREATE POLICY "Crear cuenta bancaria propia"
  ON public.bank_accounts FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid());
DROP POLICY IF EXISTS "Editar cuenta bancaria propia" ON public.bank_accounts;
CREATE POLICY "Editar cuenta bancaria propia"
  ON public.bank_accounts FOR UPDATE TO authenticated
  USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());
DROP POLICY IF EXISTS "Borrar cuenta bancaria propia" ON public.bank_accounts;
CREATE POLICY "Borrar cuenta bancaria propia"
  ON public.bank_accounts FOR DELETE TO authenticated
  USING (user_id = auth.uid());

-- Normaliza y valida (RUT con dígito verificador), y deja registro sin exponer el número completo.
CREATE OR REPLACE FUNCTION public.bank_accounts_before_write()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_body TEXT;
  v_dv TEXT;
  v_sum INTEGER := 0;
  v_mul INTEGER := 2;
  v_calc TEXT;
  i INTEGER;
BEGIN
  NEW.holder_name := trim(NEW.holder_name);
  NEW.bank := trim(NEW.bank);
  NEW.holder_rut := public.normalize_rut(NEW.holder_rut);
  NEW.account_number := regexp_replace(COALESCE(NEW.account_number, ''), '[^0-9]', '', 'g');
  NEW.email := NULLIF(lower(trim(COALESCE(NEW.email, ''))), '');
  IF NEW.holder_rut IS NULL OR length(NEW.holder_rut) < 8 THEN
    RAISE EXCEPTION 'El RUT del titular no es válido';
  END IF;
  v_body := left(NEW.holder_rut, length(NEW.holder_rut) - 1);
  v_dv := right(NEW.holder_rut, 1);
  FOR i IN REVERSE length(v_body)..1 LOOP
    v_sum := v_sum + substr(v_body, i, 1)::int * v_mul;
    v_mul := CASE WHEN v_mul = 7 THEN 2 ELSE v_mul + 1 END;
  END LOOP;
  v_calc := CASE 11 - (v_sum % 11) WHEN 11 THEN '0' WHEN 10 THEN 'K' ELSE (11 - (v_sum % 11))::text END;
  IF v_calc <> v_dv THEN
    RAISE EXCEPTION 'El RUT del titular no es válido';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    NEW.user_id := OLD.user_id;
    NEW.created_at := OLD.created_at;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS bank_accounts_before_write ON public.bank_accounts;
CREATE TRIGGER bank_accounts_before_write
  BEFORE INSERT OR UPDATE ON public.bank_accounts
  FOR EACH ROW EXECUTE FUNCTION public.bank_accounts_before_write();

CREATE OR REPLACE FUNCTION public.bank_accounts_after_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    PERFORM public.write_audit('BANK_ACCOUNT_DELETED', 'security', OLD.user_id::text, jsonb_build_object('bank', OLD.bank));
    RETURN OLD;
  END IF;
  PERFORM public.write_audit('BANK_ACCOUNT_SAVED', 'security', NEW.user_id::text,
    jsonb_build_object('bank', NEW.bank, 'accountType', NEW.account_type,
                       'accountLast4', right(NEW.account_number, 4), 'new', TG_OP = 'INSERT'));
  -- Las devoluciones que esperaban estos datos quedan listas para transferir.
  UPDATE public.refund_transfers SET status = 'pending', updated_at = now()
  WHERE tenant_id = NEW.user_id AND status = 'awaiting_data';
  RETURN NEW;
END;
$$;

-- ---------- Reembolsos por transferencia ----------
CREATE TABLE IF NOT EXISTS public.refund_transfers (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('rtr'),
  reservation_id TEXT NOT NULL UNIQUE REFERENCES public.reservations(id) ON DELETE RESTRICT,
  tenant_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  amount_clp NUMERIC(12,0) NOT NULL CHECK (amount_clp > 0),
  reason TEXT CHECK (reason IS NULL OR length(reason) <= 300),
  status TEXT NOT NULL DEFAULT 'awaiting_data' CHECK (status IN ('awaiting_data', 'pending', 'paid', 'cancelled')),
  bank_snapshot JSONB,
  transfer_reference TEXT CHECK (transfer_reference IS NULL OR length(transfer_reference) <= 200),
  paid_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.refund_transfers IS 'Devoluciones al arrendatario por transferencia bancaria';
CREATE INDEX IF NOT EXISTS idx_refund_transfers_tenant ON public.refund_transfers (tenant_id);
CREATE INDEX IF NOT EXISTS idx_refund_transfers_status ON public.refund_transfers (status) WHERE status IN ('awaiting_data', 'pending');
ALTER TABLE public.refund_transfers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Reembolso por transferencia propio o admin" ON public.refund_transfers;
CREATE POLICY "Reembolso por transferencia propio o admin"
  ON public.refund_transfers FOR SELECT TO authenticated
  USING (tenant_id = auth.uid() OR public.is_admin());

DROP TRIGGER IF EXISTS bank_accounts_after_write ON public.bank_accounts;
CREATE TRIGGER bank_accounts_after_write
  AFTER INSERT OR UPDATE OR DELETE ON public.bank_accounts
  FOR EACH ROW EXECUTE FUNCTION public.bank_accounts_after_write();

CREATE OR REPLACE FUNCTION public.refund_transfer_events()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.write_audit('REFUND_TRANSFER_REQUESTED', 'warning', COALESCE(auth.uid()::text, 'system'),
      jsonb_build_object('refundTransferId', NEW.id, 'reservationId', NEW.reservation_id,
                         'tenantId', NEW.tenant_id, 'amountClp', NEW.amount_clp, 'reason', NEW.reason, 'status', NEW.status));
    PERFORM public.notify_user(NEW.tenant_id, 'Tu devolución será por transferencia',
      CASE WHEN NEW.status = 'awaiting_data'
        THEN format('Te devolveremos $%s CLP por transferencia. Ingresa tus datos bancarios en Billetera para recibirla.',
                    to_char(NEW.amount_clp, 'FM999G999G999'))
        ELSE format('Te devolveremos $%s CLP por transferencia a la cuenta que registraste.', to_char(NEW.amount_clp, 'FM999G999G999'))
      END,
      'warning', '/billetera');
  ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
    PERFORM public.write_audit('REFUND_TRANSFER_' || upper(NEW.status), 'security', COALESCE(auth.uid()::text, 'system'),
      jsonb_build_object('refundTransferId', NEW.id, 'reservationId', NEW.reservation_id, 'tenantId', NEW.tenant_id,
                         'from', OLD.status, 'to', NEW.status, 'amountClp', NEW.amount_clp,
                         'transferReference', NEW.transfer_reference));
    IF NEW.status = 'paid' THEN
      PERFORM public.notify_user(NEW.tenant_id, 'Devolución transferida',
        format('Te transferimos $%s CLP. Comprobante: %s.', to_char(NEW.amount_clp, 'FM999G999G999'),
               COALESCE(NEW.transfer_reference, 'sin referencia')),
        'success', '/my-bookings');
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS refund_transfer_events ON public.refund_transfers;
CREATE TRIGGER refund_transfer_events
  AFTER INSERT OR UPDATE ON public.refund_transfers
  FOR EACH ROW EXECUTE FUNCTION public.refund_transfer_events();

-- Pide la devolución por transferencia de una reserva con reembolso pendiente.
-- La usan administración y el servidor (cuando Transbank no puede devolver a la tarjeta).
CREATE OR REPLACE FUNCTION public.request_refund_transfer(p_reservation_id TEXT, p_reason TEXT DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r public.reservations;
  v_id TEXT;
  v_has_bank BOOLEAN;
BEGIN
  IF NOT (COALESCE(public.is_admin(), false) OR COALESCE(public.is_trusted_context(), false)) THEN
    RAISE EXCEPTION 'Solo administración puede pedir una devolución por transferencia';
  END IF;
  SELECT * INTO r FROM public.reservations WHERE id = p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'La reserva no existe';
  END IF;
  SELECT id INTO v_id FROM public.refund_transfers WHERE reservation_id = r.id;
  IF v_id IS NOT NULL THEN
    RETURN v_id;
  END IF;
  IF r.payment_status <> 'refund_pending' OR COALESCE(r.refund_amount_clp, 0) <= 0 THEN
    RAISE EXCEPTION 'Esta reserva no tiene una devolución pendiente';
  END IF;
  v_has_bank := EXISTS (SELECT 1 FROM public.bank_accounts b WHERE b.user_id = r.tenant_id);
  INSERT INTO public.refund_transfers (reservation_id, tenant_id, amount_clp, reason, status)
  VALUES (r.id, r.tenant_id, r.refund_amount_clp,
          left(NULLIF(trim(COALESCE(p_reason, '')), ''), 300),
          CASE WHEN v_has_bank THEN 'pending' ELSE 'awaiting_data' END)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_mark_refund_transfer_paid(p_id TEXT, p_reference TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  t public.refund_transfers;
  b public.bank_accounts;
  v_prev TEXT;
  v_total NUMERIC;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  IF COALESCE(length(trim(p_reference)), 0) < 3 THEN
    RAISE EXCEPTION 'Indica el número o referencia de la transferencia';
  END IF;
  SELECT * INTO t FROM public.refund_transfers WHERE id = p_id FOR UPDATE;
  IF NOT FOUND OR t.status <> 'pending' THEN
    RAISE EXCEPTION 'La devolución no existe, ya fue pagada o le faltan los datos bancarios';
  END IF;
  SELECT * INTO b FROM public.bank_accounts WHERE user_id = t.tenant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'El arrendatario no tiene una cuenta bancaria registrada';
  END IF;
  UPDATE public.refund_transfers
  SET status = 'paid', transfer_reference = left(trim(p_reference), 200), paid_at = now(), updated_at = now(),
      bank_snapshot = jsonb_build_object('holderName', b.holder_name, 'holderRut', b.holder_rut, 'bank', b.bank,
                                         'accountType', b.account_type, 'accountNumber', b.account_number)
  WHERE id = t.id;

  SELECT total_clp INTO v_total FROM public.reservations WHERE id = t.reservation_id;
  v_prev := public.begin_trusted();
  UPDATE public.reservations
  SET payment_status = CASE WHEN t.amount_clp >= v_total THEN 'refunded' ELSE 'partially_refunded' END
  WHERE id = t.reservation_id AND payment_status = 'refund_pending';
  PERFORM public.end_trusted(v_prev);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_refund_transfers()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  RETURN jsonb_build_object(
    'items', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', t.id, 'reservationId', t.reservation_id, 'tenantId', t.tenant_id,
        'tenantName', p.full_name, 'tenantEmail', p.email, 'spaceTitle', s.title,
        'amountClp', t.amount_clp, 'reason', t.reason, 'status', t.status,
        'transferReference', t.transfer_reference, 'paidAt', t.paid_at, 'createdAt', t.created_at,
        'bank', CASE WHEN t.status = 'paid' THEN t.bank_snapshot ELSE (
          SELECT jsonb_build_object('holderName', b.holder_name, 'holderRut', b.holder_rut, 'bank', b.bank,
                                    'accountType', b.account_type, 'accountNumber', b.account_number, 'email', b.email)
          FROM public.bank_accounts b WHERE b.user_id = t.tenant_id) END
      ) ORDER BY (t.status = 'paid'), t.created_at DESC)
      FROM public.refund_transfers t
      JOIN public.profiles p ON p.id = t.tenant_id
      JOIN public.reservations r ON r.id = t.reservation_id
      LEFT JOIN public.spaces s ON s.id = r.space_id
      WHERE t.status <> 'cancelled' AND (t.status <> 'paid' OR t.paid_at > now() - interval '90 days')
    ), '[]'::jsonb),
    -- Devoluciones pendientes que todavía no pasan a transferencia (p. ej. Transbank aún no las procesa).
    'candidates', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'reservationId', r.id, 'tenantName', p.full_name, 'spaceTitle', s.title,
        'amountClp', r.refund_amount_clp, 'cancelledAt', r.cancelled_at, 'status', r.status
      ) ORDER BY r.cancelled_at NULLS LAST)
      FROM public.reservations r
      JOIN public.profiles p ON p.id = r.tenant_id
      LEFT JOIN public.spaces s ON s.id = r.space_id
      WHERE r.payment_status = 'refund_pending' AND COALESCE(r.refund_amount_clp, 0) > 0
        AND NOT EXISTS (SELECT 1 FROM public.refund_transfers t WHERE t.reservation_id = r.id)
    ), '[]'::jsonb)
  );
END;
$$;

-- ---------- Depósitos semanales a propietarios (cada martes) ----------
ALTER TABLE public.owner_payouts
  ADD COLUMN IF NOT EXISTS scheduled_for DATE,
  ADD COLUMN IF NOT EXISTS paid_batch DATE,
  ADD COLUMN IF NOT EXISTS bank_snapshot JSONB;
CREATE INDEX IF NOT EXISTS idx_owner_payouts_schedule ON public.owner_payouts (status, scheduled_for);

-- Primer martes posterior a una fecha (si es martes, el de la semana siguiente).
CREATE OR REPLACE FUNCTION public.next_payout_tuesday(p_from DATE)
RETURNS DATE
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT p_from + CASE WHEN (9 - extract(isodow FROM p_from)::int) % 7 = 0 THEN 7
                       ELSE (9 - extract(isodow FROM p_from)::int) % 7 END;
$$;

CREATE OR REPLACE FUNCTION public.owner_payouts_schedule()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.scheduled_for IS NULL THEN
    NEW.scheduled_for := public.next_payout_tuesday(public.chile_today());
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS owner_payouts_schedule ON public.owner_payouts;
CREATE TRIGGER owner_payouts_schedule
  BEFORE INSERT ON public.owner_payouts
  FOR EACH ROW EXECUTE FUNCTION public.owner_payouts_schedule();

UPDATE public.owner_payouts
SET scheduled_for = public.next_payout_tuesday((created_at AT TIME ZONE 'America/Santiago')::date)
WHERE scheduled_for IS NULL;

-- Resumen del martes: lo que se debe depositar a cada propietario. Incluye lo
-- atrasado de semanas anteriores que sigue sin pagar.
CREATE OR REPLACE FUNCTION public.admin_payout_week(p_week DATE DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_week DATE;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  v_week := COALESCE(p_week,
    CASE WHEN extract(isodow FROM public.chile_today()) = 2 THEN public.chile_today()
         ELSE public.next_payout_tuesday(public.chile_today()) END);
  IF extract(isodow FROM v_week) <> 2 THEN
    RAISE EXCEPTION 'La fecha de depósito debe ser un martes';
  END IF;

  RETURN jsonb_build_object(
    'week', v_week,
    'cutoff', v_week - 1,
    'owners', COALESCE((
      SELECT jsonb_agg(o ORDER BY o->>'ownerName')
      FROM (
        SELECT jsonb_build_object(
          'ownerId', po.owner_id,
          'ownerName', p.full_name,
          'ownerEmail', p.email,
          'totalClp', sum(po.amount_clp),
          'count', count(*),
          'overdue', bool_or(po.scheduled_for < v_week),
          'attempts', max(po.payout_attempts),
          'error', max(po.payout_error),
          'bank', (SELECT jsonb_build_object('holderName', b.holder_name, 'holderRut', b.holder_rut, 'bank', b.bank,
                                             'accountType', b.account_type, 'accountNumber', b.account_number, 'email', b.email)
                   FROM public.bank_accounts b WHERE b.user_id = po.owner_id),
          'items', jsonb_agg(jsonb_build_object(
            'id', po.id, 'reservationId', po.reservation_id, 'spaceTitle', s.title,
            'grossClp', po.gross_clp, 'ownerCommissionClp', po.owner_commission_clp,
            'amountClp', po.amount_clp, 'scheduledFor', po.scheduled_for) ORDER BY po.scheduled_for, po.created_at)
        ) AS o
        FROM public.owner_payouts po
        JOIN public.profiles p ON p.id = po.owner_id
        JOIN public.reservations r ON r.id = po.reservation_id
        LEFT JOIN public.spaces s ON s.id = r.space_id
        WHERE po.status = 'pending' AND po.scheduled_for <= v_week
        GROUP BY po.owner_id, p.full_name, p.email
      ) q
    ), '[]'::jsonb),
    'onHold', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', po.id, 'reservationId', po.reservation_id, 'ownerName', p.full_name,
                                          'amountClp', po.amount_clp, 'scheduledFor', po.scheduled_for) ORDER BY po.created_at)
      FROM public.owner_payouts po JOIN public.profiles p ON p.id = po.owner_id
      WHERE po.status = 'on_hold'
    ), '[]'::jsonb),
    'upcomingClp', COALESCE((SELECT sum(amount_clp) FROM public.owner_payouts WHERE status = 'pending' AND scheduled_for > v_week), 0),
    'history', COALESCE((
      SELECT jsonb_agg(h ORDER BY h->>'paidAt' DESC)
      FROM (
        SELECT jsonb_build_object('week', po.paid_batch, 'ownerName', p.full_name, 'totalClp', sum(po.amount_clp),
                                  'count', count(*), 'reference', min(po.transfer_reference), 'paidAt', max(po.paid_at)) AS h
        FROM public.owner_payouts po JOIN public.profiles p ON p.id = po.owner_id
        WHERE po.status = 'paid' AND po.paid_at > now() - interval '120 days'
        GROUP BY po.owner_id, p.full_name, po.paid_batch, po.transfer_reference
        ORDER BY max(po.paid_at) DESC
        LIMIT 30
      ) x
    ), '[]'::jsonb)
  );
END;
$$;

-- Registra como depositado todo lo pendiente de un propietario hasta un martes (una
-- sola transferencia). La usan el admin (a mano) y el depósito automático.
CREATE OR REPLACE FUNCTION public.payout_complete_owner_week(
  p_owner UUID, p_week DATE, p_reference TEXT, p_actor TEXT, p_provider TEXT DEFAULT 'manual'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b public.bank_accounts;
  v_count INTEGER;
  v_total NUMERIC;
  v_snapshot JSONB;
  v_ref TEXT := left(trim(COALESCE(p_reference, '')), 200);
BEGIN
  IF length(v_ref) < 3 THEN
    RAISE EXCEPTION 'Indica el número o referencia de la transferencia';
  END IF;
  SELECT * INTO b FROM public.bank_accounts WHERE user_id = p_owner;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'El propietario no tiene una cuenta bancaria registrada';
  END IF;
  v_snapshot := jsonb_build_object('holderName', b.holder_name, 'holderRut', b.holder_rut, 'bank', b.bank,
                                   'accountType', b.account_type, 'accountNumber', b.account_number,
                                   'provider', p_provider);
  -- Una sola notificación al propietario (las liquidaciones del lote no avisan una a una).
  PERFORM set_config('spotly.payout_batch', 'on', true);
  UPDATE public.owner_payouts
  SET status = 'paid', transfer_reference = v_ref, paid_at = now(),
      paid_batch = p_week, bank_snapshot = v_snapshot, payout_error = NULL,
      last_attempt_at = now(), payout_attempts = payout_attempts + 1, updated_at = now()
  WHERE owner_id = p_owner AND status = 'pending' AND scheduled_for <= p_week;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  PERFORM set_config('spotly.payout_batch', 'off', true);
  IF v_count = 0 THEN
    RAISE EXCEPTION 'No hay depósitos pendientes de este propietario para ese martes';
  END IF;
  SELECT sum(amount_clp) INTO v_total FROM public.owner_payouts
  WHERE owner_id = p_owner AND paid_batch = p_week AND transfer_reference = v_ref;

  PERFORM public.write_audit('PAYOUT_BATCH_PAID', 'security', p_actor,
    jsonb_build_object('ownerId', p_owner, 'week', p_week, 'count', v_count, 'amountClp', v_total,
                       'transferReference', v_ref, 'bank', b.bank, 'provider', p_provider,
                       'accountLast4', right(b.account_number, 4)));
  PERFORM public.notify_user(p_owner, 'Depósito del martes enviado',
    format('Te depositamos $%s CLP por %s arriendo%s terminado%s en tu cuenta %s terminada en %s. Comprobante: %s.',
      to_char(v_total, 'FM999G999G999'), v_count, CASE WHEN v_count = 1 THEN '' ELSE 's' END,
      CASE WHEN v_count = 1 THEN '' ELSE 's' END, b.bank, right(b.account_number, 4), v_ref),
    'success', '/owner');
  RETURN jsonb_build_object('count', v_count, 'amountClp', v_total, 'reference', v_ref);
END;
$$;

-- El admin registra a mano una transferencia hecha por fuera.
CREATE OR REPLACE FUNCTION public.admin_pay_owner_week(p_owner UUID, p_week DATE, p_reference TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  RETURN public.payout_complete_owner_week(p_owner, p_week, p_reference, auth.uid()::text, 'manual');
END;
$$;

-- ---------- Depósito automático ----------
-- Todos los días a las 10:00 (pg_cron) se depositan las liquidaciones pendientes cuyo
-- martes ya llegó; los martes es cuando entra el lote de la semana y el resto de los
-- días solo se reintentan las que fallaron. Proveedor:
--   'simulado' → la transferencia se simula aquí mismo (proyecto de título).
--   'fintoc'   → la hace /api/payouts con la API de Fintoc; este job no hace nada.
-- Si falla 3 veces seguidas (p. ej., cuenta bancaria inválida), deja de reintentar
-- y avisa al admin; el admin puede reintentar o registrar el depósito a mano.
ALTER TABLE public.owner_payouts
  ADD COLUMN IF NOT EXISTS payout_attempts INTEGER NOT NULL DEFAULT 0 CHECK (payout_attempts >= 0),
  ADD COLUMN IF NOT EXISTS payout_error TEXT CHECK (payout_error IS NULL OR length(payout_error) <= 300),
  ADD COLUMN IF NOT EXISTS last_attempt_at TIMESTAMPTZ;
ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS payout_provider TEXT NOT NULL DEFAULT 'simulado'
    CHECK (payout_provider IN ('simulado', 'fintoc', 'manual')),
  ADD COLUMN IF NOT EXISTS payout_last_run_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS payout_last_run JSONB;

-- Revisa que la cuenta del propietario sirva para transferir. NULL = está bien.
CREATE OR REPLACE FUNCTION public.payout_bank_problem(p_owner UUID)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b public.bank_accounts;
BEGIN
  SELECT * INTO b FROM public.bank_accounts WHERE user_id = p_owner;
  IF NOT FOUND THEN
    RETURN 'No tiene una cuenta bancaria registrada';
  END IF;
  IF length(regexp_replace(COALESCE(b.account_number, ''), '\D', '', 'g')) < 4 THEN
    RETURN 'El número de cuenta no es válido';
  END IF;
  IF length(COALESCE(public.normalize_rut(b.holder_rut), '')) < 8 THEN
    RETURN 'El RUT del titular de la cuenta no es válido';
  END IF;
  IF COALESCE(trim(b.bank), '') = '' THEN
    RETURN 'Falta el banco de la cuenta';
  END IF;
  RETURN NULL;
END;
$$;

-- Registra un intento fallido para todo lo pendiente del propietario hasta ese martes.
CREATE OR REPLACE FUNCTION public.payout_record_failure(p_owner UUID, p_week DATE, p_error TEXT)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_attempts INTEGER;
  v_total NUMERIC;
  v_admin UUID;
  v_name TEXT;
BEGIN
  UPDATE public.owner_payouts
  SET payout_attempts = payout_attempts + 1, payout_error = left(p_error, 300),
      last_attempt_at = now(), updated_at = now()
  WHERE owner_id = p_owner AND status = 'pending' AND scheduled_for <= p_week;
  SELECT max(payout_attempts), sum(amount_clp) INTO v_attempts, v_total
  FROM public.owner_payouts WHERE owner_id = p_owner AND status = 'pending' AND scheduled_for <= p_week;
  SELECT full_name INTO v_name FROM public.profiles WHERE id = p_owner;

  PERFORM public.write_audit('PAYOUT_AUTO_FAILED', 'warning', 'system',
    jsonb_build_object('ownerId', p_owner, 'week', p_week, 'error', p_error, 'attempts', v_attempts, 'amountClp', v_total));
  -- Al propietario: un aviso en el primer intento, para que corrija su cuenta.
  IF v_attempts = 1 THEN
    PERFORM public.notify_user(p_owner, 'No pudimos depositarte',
      format('Tu depósito de $%s CLP no se pudo enviar: %s. Revisa tu cuenta bancaria en Mi perfil; lo reintentamos solos cada día.',
             to_char(v_total, 'FM999G999G999'), p_error),
      'warning', '/profile');
  END IF;
  -- Al admin: cuando se agotan los reintentos automáticos.
  IF v_attempts = 3 THEN
    FOR v_admin IN SELECT id FROM public.profiles WHERE role = 'admin' LOOP
      PERFORM public.notify_user(v_admin, 'Depósito automático detenido',
        format('El depósito de %s ($%s CLP) falló 3 veces: %s. Revísalo en Ganancias → Depósitos del martes.',
               COALESCE(v_name, 'un propietario'), to_char(v_total, 'FM999G999G999'), p_error),
        'warning', '/admin');
    END LOOP;
  END IF;
  RETURN v_attempts;
END;
$$;

-- Ejecuta los depósitos pendientes (modo simulado). p_force reintenta también los
-- que ya agotaron los 3 intentos automáticos (lo usa el botón del admin).
CREATE OR REPLACE FUNCTION public.run_due_payouts(p_actor TEXT DEFAULT 'system', p_force BOOLEAN DEFAULT false)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_provider TEXT;
  v_today DATE := public.chile_today();
  r RECORD;
  v_problem TEXT;
  v_ref TEXT;
  v_res JSONB;
  v_sent INTEGER := 0;
  v_sent_clp NUMERIC := 0;
  v_failed INTEGER := 0;
  v_skipped INTEGER := 0;
  v_summary JSONB;
BEGIN
  SELECT payout_provider INTO v_provider FROM public.platform_settings WHERE id;
  IF COALESCE(v_provider, 'simulado') <> 'simulado' THEN
    RETURN jsonb_build_object('provider', v_provider, 'skipped', true,
      'message', 'El depósito automático lo hace otro proveedor o está en modo manual');
  END IF;

  FOR r IN
    SELECT owner_id, max(scheduled_for) AS week, max(payout_attempts) AS attempts
    FROM public.owner_payouts
    WHERE status = 'pending' AND scheduled_for <= v_today
    GROUP BY owner_id
  LOOP
    IF r.attempts >= 3 AND NOT p_force THEN
      v_skipped := v_skipped + 1;
      CONTINUE;
    END IF;
    v_problem := public.payout_bank_problem(r.owner_id);
    IF v_problem IS NOT NULL THEN
      PERFORM public.payout_record_failure(r.owner_id, r.week, v_problem);
      v_failed := v_failed + 1;
      CONTINUE;
    END IF;
    -- Referencia de la transferencia simulada (estable por propietario y martes).
    v_ref := 'SIM-' || to_char(r.week, 'YYYYMMDD') || '-' || upper(substr(md5(r.owner_id::text || r.week::text), 1, 6));
    v_res := public.payout_complete_owner_week(r.owner_id, r.week, v_ref, p_actor, 'simulado');
    v_sent := v_sent + 1;
    v_sent_clp := v_sent_clp + (v_res->>'amountClp')::numeric;
  END LOOP;

  v_summary := jsonb_build_object('provider', 'simulado', 'runAt', now(), 'actor', p_actor,
    'sent', v_sent, 'sentClp', v_sent_clp, 'failed', v_failed, 'stopped', v_skipped);
  UPDATE public.platform_settings SET payout_last_run_at = now(), payout_last_run = v_summary WHERE id;
  IF v_sent + v_failed > 0 THEN
    PERFORM public.write_audit('PAYOUT_AUTO_RUN', 'info', p_actor, v_summary);
  END IF;
  RETURN v_summary;
END;
$$;

-- Botón «Depositar ahora» del admin.
CREATE OR REPLACE FUNCTION public.admin_run_due_payouts()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  RETURN public.run_due_payouts(auth.uid()::text, true);
END;
$$;

-- Estado del depósito automático para el panel del admin.
CREATE OR REPLACE FUNCTION public.admin_payout_auto_status()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Solo administradores';
  END IF;
  RETURN (
    SELECT jsonb_build_object(
      'provider', ps.payout_provider,
      'lastRunAt', ps.payout_last_run_at,
      'lastRun', ps.payout_last_run,
      'failing', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('ownerId', f.owner_id, 'ownerName', p.full_name, 'amountClp', f.total,
                                            'attempts', f.attempts, 'error', f.err, 'lastAttemptAt', f.last_at)
                         ORDER BY f.last_at DESC)
        FROM (
          SELECT owner_id, sum(amount_clp) AS total, max(payout_attempts) AS attempts,
                 max(payout_error) AS err, max(last_attempt_at) AS last_at
          FROM public.owner_payouts
          WHERE status = 'pending' AND payout_error IS NOT NULL
          GROUP BY owner_id
        ) f JOIN public.profiles p ON p.id = f.owner_id
      ), '[]'::jsonb)
    )
    FROM public.platform_settings ps WHERE ps.id
  );
END;
$$;

-- Para /api/payouts (proveedor real, solo service_role): lote pendiente y resultado.
CREATE OR REPLACE FUNCTION public.payouts_due_batch()
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'ownerId', q.owner_id, 'week', q.week, 'amountClp', q.total, 'attempts', q.attempts,
    'bank', (SELECT jsonb_build_object('holderName', b.holder_name, 'holderRut', b.holder_rut, 'bank', b.bank,
                                       'accountType', b.account_type, 'accountNumber', b.account_number, 'email', b.email)
             FROM public.bank_accounts b WHERE b.user_id = q.owner_id),
    'problem', public.payout_bank_problem(q.owner_id))), '[]'::jsonb)
  FROM (
    SELECT owner_id, max(scheduled_for) AS week, sum(amount_clp) AS total, max(payout_attempts) AS attempts
    FROM public.owner_payouts
    WHERE status = 'pending' AND scheduled_for <= public.chile_today()
    GROUP BY owner_id
  ) q;
$$;

CREATE OR REPLACE FUNCTION public.payout_record_result(
  p_owner UUID, p_week DATE, p_ok BOOLEAN, p_reference TEXT, p_error TEXT, p_provider TEXT DEFAULT 'fintoc'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_ok THEN
    RETURN public.payout_complete_owner_week(p_owner, p_week, p_reference, 'system', p_provider);
  END IF;
  RETURN jsonb_build_object('attempts', public.payout_record_failure(p_owner, p_week, COALESCE(p_error, 'Error del proveedor')));
END;
$$;

-- ==============================================================================
-- 7d. DOCUMENTOS TRIBUTARIOS SIMULADOS (proyecto de título)
-- ==============================================================================
-- Spotly aún no es emisor electrónico ante el SII. Para demostrar el flujo se
-- emiten documentos SIMULADOS, sin valor tributario, con la misma estructura
-- que un DTE real: tipo (33 factura, 39 boleta, 61 nota de crédito), folio correlativo por
-- tipo, montos neto/IVA/total y un "timbre" (TED) que el comprobante dibuja
-- como código PDF417. Al conectar un proveedor real (OpenFactura, Bsale,
-- LibreDTE) se reemplaza la emisión y simulated pasa a false.
--   * Boleta 39 al arrendatario por la comisión Spotly 5 % + IVA (al quedar pagada).
--   * Al propietario por la comisión 10 % + IVA (al generarse su liquidación):
--     FACTURA 33 si tiene inicio de actividades (recupera el IVA como crédito
--     fiscal); BOLETA 39 si no lo tiene.
--   * Nota de crédito 61 si el cargo de servicio se devuelve completo.
DROP SEQUENCE IF EXISTS public.tax_folio_33, public.tax_folio_39, public.tax_folio_61;
CREATE SEQUENCE public.tax_folio_33 START 1;
CREATE SEQUENCE public.tax_folio_39 START 1;
CREATE SEQUENCE public.tax_folio_61 START 1;

CREATE TABLE IF NOT EXISTS public.tax_documents (
  id TEXT PRIMARY KEY DEFAULT public.generate_id('dte'),
  reservation_id TEXT NOT NULL REFERENCES public.reservations(id) ON DELETE RESTRICT,
  doc_type SMALLINT NOT NULL CHECK (doc_type IN (33, 39, 61)),  -- 33 factura, 39 boleta, 61 nota de crédito
  concept TEXT NOT NULL CHECK (concept IN ('cargo_servicio', 'comision_propietario')),
  folio BIGINT NOT NULL,
  recipient_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  recipient_name TEXT,
  recipient_rut TEXT,
  net_clp NUMERIC(12,0) NOT NULL CHECK (net_clp >= 0),
  iva_clp NUMERIC(12,0) NOT NULL CHECK (iva_clp >= 0),
  total_clp NUMERIC(12,0) NOT NULL CHECK (total_clp >= 0),
  references_folio BIGINT,
  ted TEXT NOT NULL,
  simulated BOOLEAN NOT NULL DEFAULT true,
  issued_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (doc_type, folio),
  UNIQUE (reservation_id, doc_type, concept)
);
COMMENT ON TABLE public.tax_documents IS
  'Boletas y notas de crédito SIMULADAS (sin valor tributario) para demostrar la emisión de DTE';
CREATE INDEX IF NOT EXISTS idx_tax_documents_reservation ON public.tax_documents (reservation_id);
CREATE INDEX IF NOT EXISTS idx_tax_documents_recipient ON public.tax_documents (recipient_id, issued_at DESC);

ALTER TABLE public.tax_documents ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Documentos: destinatario o admin" ON public.tax_documents;
CREATE POLICY "Documentos: destinatario o admin" ON public.tax_documents
  FOR SELECT TO authenticated
  USING (recipient_id = auth.uid() OR public.is_admin());

CREATE OR REPLACE FUNCTION public.issue_simulated_document(
  p_reservation_id TEXT, p_type SMALLINT, p_concept TEXT,
  p_recipient UUID, p_recipient_name TEXT, p_recipient_rut TEXT,
  p_total NUMERIC, p_ref_folio BIGINT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_folio BIGINT;
  v_net NUMERIC := round(p_total / 1.19);
  v_iva NUMERIC := p_total - round(p_total / 1.19);
  v_ted TEXT;
BEGIN
  IF p_total IS NULL OR p_total <= 0 THEN RETURN; END IF;
  IF EXISTS (SELECT 1 FROM public.tax_documents
             WHERE reservation_id = p_reservation_id AND doc_type = p_type AND concept = p_concept) THEN
    RETURN;
  END IF;
  v_folio := CASE p_type WHEN 61 THEN nextval('public.tax_folio_61') WHEN 33 THEN nextval('public.tax_folio_33') ELSE nextval('public.tax_folio_39') END;
  -- Estructura del TED del SII (DD = datos del documento). FRMT no es una firma real.
  v_ted := format(
    '<TED version="1.0"><DD><RE>SPOTLY-DEMO</RE><TD>%s</TD><F>%s</F><FE>%s</FE><RR>%s</RR><RSR>%s</RSR><MNT>%s</MNT><IT1>%s</IT1></DD><FRMT algoritmo="NINGUNO">SIMULADO-SIN-VALOR-TRIBUTARIO</FRMT></TED>',
    p_type, v_folio, to_char(public.chile_today(), 'YYYY-MM-DD'),
    coalesce(nullif(p_recipient_rut, ''), '66666666-6'), left(coalesce(p_recipient_name, ''), 40),
    p_total::bigint, CASE p_concept WHEN 'cargo_servicio' THEN 'Cargo de servicio Spotly' ELSE 'Comision intermediacion Spotly' END);
  INSERT INTO public.tax_documents (reservation_id, doc_type, concept, folio, recipient_id, recipient_name,
    recipient_rut, net_clp, iva_clp, total_clp, references_folio, ted)
  VALUES (p_reservation_id, p_type, p_concept, v_folio, p_recipient, p_recipient_name,
    p_recipient_rut, v_net, v_iva, p_total, p_ref_folio, v_ted);
  PERFORM public.write_audit('TAX_DOCUMENT_ISSUED', 'info', coalesce(p_recipient::text, 'sistema'),
    jsonb_build_object('reservationId', p_reservation_id, 'docType', p_type, 'folio', v_folio,
      'concept', p_concept, 'totalClp', p_total, 'simulated', true));
END;
$$;
REVOKE ALL ON FUNCTION public.issue_simulated_document(TEXT, SMALLINT, TEXT, UUID, TEXT, TEXT, NUMERIC, BIGINT) FROM PUBLIC;

-- Boleta del cargo de servicio al pagar; nota de crédito si se devuelve todo.
CREATE OR REPLACE FUNCTION public.reservations_tax_documents()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_folio BIGINT;
BEGIN
  IF NEW.payment_status = 'paid' AND (TG_OP = 'INSERT' OR OLD.payment_status IS DISTINCT FROM 'paid') THEN
    PERFORM public.issue_simulated_document(NEW.id, 39::smallint, 'cargo_servicio',
      NEW.tenant_id, NEW.tenant_name, NEW.tenant_rut, NEW.platform_fee_clp);
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.payment_status = 'refunded' AND OLD.payment_status IS DISTINCT FROM 'refunded' THEN
    SELECT folio INTO v_folio FROM public.tax_documents
    WHERE reservation_id = NEW.id AND doc_type = 39 AND concept = 'cargo_servicio';
    IF v_folio IS NOT NULL THEN
      PERFORM public.issue_simulated_document(NEW.id, 61::smallint, 'cargo_servicio',
        NEW.tenant_id, NEW.tenant_name, NEW.tenant_rut, NEW.platform_fee_clp, v_folio);
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS reservations_tax_documents ON public.reservations;
CREATE TRIGGER reservations_tax_documents
  AFTER INSERT OR UPDATE OF payment_status ON public.reservations
  FOR EACH ROW EXECUTE FUNCTION public.reservations_tax_documents();

-- Boleta de la comisión al propietario al generarse su liquidación.
CREATE OR REPLACE FUNCTION public.owner_payouts_tax_document()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r public.reservations;
BEGIN
  SELECT * INTO r FROM public.reservations WHERE id = NEW.reservation_id;
  IF FOUND AND coalesce(r.owner_commission_clp, 0) > 0 THEN
    -- Con inicio de actividades recibe FACTURA (33): puede usar el IVA de la comisión
    -- como crédito fiscal. Sin inicio de actividades, BOLETA (39).
    PERFORM public.issue_simulated_document(r.id,
      CASE WHEN EXISTS (SELECT 1 FROM public.tax_status t WHERE t.user_id = r.owner_id AND t.has_activity)
           THEN 33 ELSE 39 END::smallint,
      'comision_propietario', r.owner_id, r.owner_name, r.owner_rut, r.owner_commission_clp);
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS owner_payouts_tax_document ON public.owner_payouts;
CREATE TRIGGER owner_payouts_tax_document
  AFTER INSERT ON public.owner_payouts
  FOR EACH ROW EXECUTE FUNCTION public.owner_payouts_tax_document();


-- ------------------------------------------------------------------------------
-- 7e. CUMPLIMIENTO TRIBUTARIO DE LOS PROPIETARIOS (Ley 21.713) — SIMULADO
-- ------------------------------------------------------------------------------
-- Como plataforma digital de intermediación, Spotly debe (art. 68 Código Tributario,
-- Res. Ex. SII N° 99 y N° 168 de 2025):
--   1. Verificar que el oferente tenga INICIO DE ACTIVIDADES vigente antes de
--      intermediar, o registrar su declaración de que no está obligado a iniciarlas.
--   2. Verificar su CUMPLIMIENTO TRIBUTARIO al inicio de la relación y luego cada
--      semestre (enero y julio).
--   3. Si el oferente no acredita cumplimiento, aplicar un ANTICIPO DE IVA (hasta el
--      19 % del neto) sobre sus operaciones gravadas y enterarlo al SII en el F29.
--      (Si además interviene un operador de medios de pago, retiene solo él; aquí
--      Spotly liquida al propietario, por eso lo aplica en la liquidación.)
-- El propietario sube su carpeta tributaria electrónica (PDF del SII, muestra el inicio
-- de actividades y sus declaraciones de IVA). Un administrador la revisa, la contrasta
-- con la consulta pública "Situación tributaria de terceros" del SII y registra el
-- resultado. En producción se reemplaza por la información que el SII entrega a las
-- plataformas registradas (Ley 21.713).
CREATE TABLE IF NOT EXISTS public.tax_status (
  user_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  rut TEXT NOT NULL,
  has_activity BOOLEAN NOT NULL,          -- inicio de actividades vigente
  up_to_date BOOLEAN NOT NULL,            -- certificado de cumplimiento tributario al día
  activity_start DATE,
  activity_code TEXT,
  activity_name TEXT,
  exempt_declared BOOLEAN NOT NULL DEFAULT false,   -- declaró no estar obligado (solo sin amoblar)
  exempt_declared_at TIMESTAMPTZ,
  source TEXT NOT NULL DEFAULT 'propietario' CHECK (source IN ('propietario', 'admin', 'api')),
  simulated BOOLEAN NOT NULL DEFAULT false,
  checked_at TIMESTAMPTZ NOT NULL DEFAULT now(),   -- última revisión de un administrador
  -- Respaldo: carpeta tributaria del SII subida por el propietario (bucket tax-certificates).
  certificate_path TEXT,
  certificate_uploaded_at TIMESTAMPTZ,
  review_status TEXT NOT NULL DEFAULT 'none' CHECK (review_status IN ('none', 'pending', 'reviewed', 'rejected')),
  review_note TEXT,
  reviewed_at TIMESTAMPTZ,
  reviewed_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL
);
COMMENT ON TABLE public.tax_status IS
  'Inicio de actividades y cumplimiento tributario del propietario, revisado por un administrador con su carpeta tributaria del SII (Ley 21.713)';

ALTER TABLE public.tax_status ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Situación tributaria: propia o admin" ON public.tax_status;
CREATE POLICY "Situación tributaria: propia o admin" ON public.tax_status
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_admin());

-- Inicio del semestre de revisión vigente (1 de enero o 1 de julio, hora de Chile).
CREATE OR REPLACE FUNCTION public.tax_semester_start(p_day DATE DEFAULT NULL)
RETURNS DATE
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT make_date(extract(year FROM d)::int, CASE WHEN extract(month FROM d) >= 7 THEN 7 ELSE 1 END, 1)
  FROM (SELECT COALESCE(p_day, public.chile_today()) AS d) x;
$$;

-- La carpeta tributaria vale 90 días desde que se sube (sin carpeta, desde la última
-- revisión del administrador). Después hay que subirla de nuevo.
CREATE OR REPLACE FUNCTION public.tax_certificate_valid_until(p_user UUID)
RETURNS TIMESTAMPTZ
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(certificate_uploaded_at, checked_at) + interval '90 days'
  FROM public.tax_status WHERE user_id = p_user;
$$;

-- ¿Acredita cumplimiento? Inicio de actividades + al día + carpeta de los últimos 90 días.
CREATE OR REPLACE FUNCTION public.owner_tax_compliant(p_user UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE((
    SELECT has_activity AND up_to_date
       AND COALESCE(certificate_uploaded_at, checked_at) + interval '90 days' > now()
    FROM public.tax_status WHERE user_id = p_user), false);
$$;

-- ¿Subió su carpeta (vigente) y falta que un administrador la revise?
CREATE OR REPLACE FUNCTION public.owner_tax_pending(p_user UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE((
    SELECT review_status = 'pending' AND certificate_uploaded_at + interval '90 days' > now()
    FROM public.tax_status WHERE user_id = p_user), false);
$$;

-- ¿Puede cobrar IVA (publicar como amoblado)?
CREATE OR REPLACE FUNCTION public.owner_tax_ok(p_user UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.owner_tax_compliant(p_user);
$$;

-- ¿Puede publicar? Inicio de actividades vigente, o declaración de no obligado.
CREATE OR REPLACE FUNCTION public.owner_can_publish(p_user UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE((SELECT has_activity OR exempt_declared FROM public.tax_status WHERE user_id = p_user), false)
      OR public.owner_tax_pending(p_user);
$$;

-- Consulta (simulada) de la situación tributaria del usuario conectado, por su RUT.
-- El propietario sube su carpeta tributaria (ya está en Storage: tax-certificates/{uid}/...)
-- y queda pendiente de revisión. Mientras tanto se mantiene lo último que aprobó un
-- administrador (si el semestre cambió, no acredita cumplimiento hasta la nueva revisión).
CREATE OR REPLACE FUNCTION public.submit_tax_certificate(p_path TEXT)
RETURNS public.tax_status
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_rut TEXT;
  v_name TEXT;
  v_row public.tax_status;
  a RECORD;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Debes iniciar sesión'; END IF;
  IF p_path IS NULL OR split_part(p_path, '/', 1) <> v_uid::text THEN
    RAISE EXCEPTION 'Archivo no válido';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'tax-certificates' AND o.name = p_path) THEN
    RAISE EXCEPTION 'No encontramos el archivo. Vuelve a subirlo.';
  END IF;
  SELECT rut, full_name INTO v_rut, v_name FROM public.profiles WHERE id = v_uid;
  IF v_rut IS NULL THEN RAISE EXCEPTION 'Tu perfil no tiene RUT'; END IF;

  INSERT INTO public.tax_status AS t (user_id, rut, has_activity, up_to_date, source, simulated, checked_at,
                                      certificate_path, certificate_uploaded_at, review_status)
  VALUES (v_uid, v_rut, false, false, 'propietario', false, now(), p_path, now(), 'pending')
  ON CONFLICT (user_id) DO UPDATE SET
    rut = EXCLUDED.rut,
    certificate_path = EXCLUDED.certificate_path,
    certificate_uploaded_at = now(),
    review_status = 'pending',
    review_note = NULL
  RETURNING * INTO v_row;

  PERFORM public.write_audit('TAX_CERTIFICATE_SUBMITTED', 'info', v_uid::text, jsonb_build_object('path', p_path));
  FOR a IN SELECT id FROM public.profiles WHERE role = 'admin' LOOP
    PERFORM public.notify_user(a.id, 'Carpeta tributaria por revisar',
      COALESCE(v_name, 'Un propietario') || ' subió su carpeta tributaria del SII.', 'info', '/admin');
  END LOOP;
  RETURN v_row;
END;
$$;

-- Declaración del propietario: su actividad no está sujeta a iniciar actividades
-- (por ejemplo, arriendo ocasional de un inmueble sin amoblar). Queda registrada para
-- informarla al SII. No sirve para espacios amoblados (esos llevan IVA).
CREATE OR REPLACE FUNCTION public.declare_tax_exemption()
RETURNS public.tax_status
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_rut TEXT;
  v_row public.tax_status;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Debes iniciar sesión'; END IF;
  SELECT rut INTO v_rut FROM public.profiles WHERE id = v_uid;
  IF v_rut IS NULL THEN RAISE EXCEPTION 'Tu perfil no tiene RUT'; END IF;
  INSERT INTO public.tax_status AS t (user_id, rut, has_activity, up_to_date, exempt_declared, exempt_declared_at, source, checked_at)
  VALUES (v_uid, v_rut, false, false, true, now(), 'propietario', now())
  ON CONFLICT (user_id) DO UPDATE SET exempt_declared = true, exempt_declared_at = now()
  RETURNING * INTO v_row;
  PERFORM public.write_audit('TAX_EXEMPTION_DECLARED', 'info', v_uid::text, jsonb_build_object('rut', v_rut));
  RETURN v_row;
END;
$$;

-- El administrador registra el resultado tras revisar la carpeta tributaria y la consulta
-- pública del SII. Queda como revisión del semestre vigente.
CREATE OR REPLACE FUNCTION public.admin_set_tax_status(p_user UUID, p_has_activity BOOLEAN, p_up_to_date BOOLEAN)
RETURNS public.tax_status
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.tax_status;
  v_rut TEXT;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Solo un administrador puede hacer esto'; END IF;
  SELECT rut INTO v_rut FROM public.profiles WHERE id = p_user;
  IF v_rut IS NULL THEN RAISE EXCEPTION 'Usuario no encontrado'; END IF;
  INSERT INTO public.tax_status AS t (user_id, rut, has_activity, up_to_date, activity_code, activity_name, source, simulated, checked_at)
  VALUES (p_user, v_rut, p_has_activity, p_has_activity AND p_up_to_date,
          CASE WHEN p_has_activity THEN '681012' END,
          CASE WHEN p_has_activity THEN 'Alquiler de bienes inmuebles amoblados o con equipos y maquinarias' END,
          'admin', false, now())
  ON CONFLICT (user_id) DO UPDATE SET
    has_activity = EXCLUDED.has_activity,
    up_to_date = EXCLUDED.up_to_date,
    activity_code = COALESCE(t.activity_code, EXCLUDED.activity_code),
    activity_name = COALESCE(t.activity_name, EXCLUDED.activity_name),
    source = 'admin',
    simulated = false,
    checked_at = now(),
    review_status = CASE WHEN t.certificate_path IS NULL THEN t.review_status ELSE 'reviewed' END,
    review_note = NULL,
    reviewed_at = now(),
    reviewed_by = auth.uid()
  RETURNING * INTO v_row;
  PERFORM public.write_audit('TAX_STATUS_SET_BY_ADMIN', 'warning', auth.uid()::text,
    jsonb_build_object('targetUserId', p_user, 'hasActivity', v_row.has_activity, 'upToDate', v_row.up_to_date,
                       'certificate', v_row.certificate_path));
  PERFORM public.notify_user(p_user, 'Revisamos tu situación tributaria',
    CASE WHEN v_row.has_activity AND v_row.up_to_date THEN 'Tu inicio de actividades y cumplimiento tributario están al día.'
         WHEN v_row.has_activity THEN 'Tienes inicio de actividades, pero el SII informa incumplimientos. Revisa el detalle en Ganancias.'
         ELSE 'Tu carpeta tributaria no muestra inicio de actividades. Revisa el detalle en Ganancias.' END,
    'info', '/owner');
  RETURN v_row;
END;
$$;

-- El administrador rechaza el archivo (ilegible, de otra persona, vencido…) y le dice por qué.
CREATE OR REPLACE FUNCTION public.admin_reject_tax_certificate(p_user UUID, p_note TEXT)
RETURNS public.tax_status
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.tax_status;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Solo un administrador puede hacer esto'; END IF;
  IF COALESCE(btrim(p_note), '') = '' THEN RAISE EXCEPTION 'Indica el motivo del rechazo'; END IF;
  UPDATE public.tax_status SET review_status = 'rejected', review_note = left(btrim(p_note), 500),
         reviewed_at = now(), reviewed_by = auth.uid()
   WHERE user_id = p_user AND certificate_path IS NOT NULL
  RETURNING * INTO v_row;
  IF NOT FOUND THEN RAISE EXCEPTION 'Este usuario no ha subido su carpeta tributaria'; END IF;
  PERFORM public.write_audit('TAX_CERTIFICATE_REJECTED', 'warning', auth.uid()::text,
    jsonb_build_object('targetUserId', p_user, 'note', v_row.review_note));
  PERFORM public.notify_user(p_user, 'Tu carpeta tributaria fue rechazada', 'Motivo: ' || v_row.review_note || '. Súbela de nuevo desde Ganancias.', 'warning', '/owner');
  RETURN v_row;
END;
$$;

-- Revisión de un espacio nuevo por el administrador: aprueba (lo publica) o rechaza con
-- motivo (queda pausado). Si el propietario tiene su carpeta tributaria por revisar,
-- p_tax_ok registra el resultado en el mismo paso. Le avisa al propietario.
CREATE OR REPLACE FUNCTION public.admin_review_space(p_space_id TEXT, p_approve BOOLEAN, p_note TEXT DEFAULT NULL, p_tax_ok BOOLEAN DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  s RECORD;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Solo un administrador puede hacer esto'; END IF;
  SELECT id, owner_id, title, is_furnished, status INTO s FROM public.spaces WHERE id = p_space_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Espacio no encontrado'; END IF;

  IF p_tax_ok IS NOT NULL AND public.owner_tax_pending(s.owner_id) THEN
    PERFORM public.admin_set_tax_status(s.owner_id, p_tax_ok, p_tax_ok);
  END IF;

  IF p_approve THEN
    IF s.is_furnished AND NOT public.owner_tax_compliant(s.owner_id) THEN
      RAISE EXCEPTION 'Este espacio es amoblado y el propietario no acredita inicio de actividades al día. Revisa su carpeta tributaria o edita el espacio como sin amoblar.';
    END IF;
    UPDATE public.spaces SET status = 'active', is_verified = true WHERE id = s.id;
    PERFORM public.notify_user(s.owner_id, 'Tu espacio fue aprobado',
      '«' || s.title || '» ya está publicado en Spotly.', 'success', '/owner');
  ELSE
    IF COALESCE(btrim(p_note), '') = '' THEN RAISE EXCEPTION 'Indica el motivo del rechazo'; END IF;
    UPDATE public.spaces SET status = 'paused', is_verified = false WHERE id = s.id;
    PERFORM public.notify_user(s.owner_id, 'Tu espacio necesita cambios',
      '«' || s.title || '» no fue aprobado. Motivo: ' || left(btrim(p_note), 400) || '. Edítalo y vuelve a enviarlo.', 'warning', '/owner');
  END IF;
  PERFORM public.write_audit(CASE WHEN p_approve THEN 'ADMIN_SPACE_APPROVED' ELSE 'ADMIN_SPACE_REJECTED' END, 'security', auth.uid()::text,
    jsonb_build_object('spaceId', s.id, 'title', s.title, 'note', p_note, 'taxOk', p_tax_ok));
  RETURN CASE WHEN p_approve THEN 'active' ELSE 'paused' END;
END;
$$;

-- Moderación de un espacio ya revisado: pausar (con motivo), reactivar (mensaje
-- opcional) o eliminar (con motivo). Siempre avisa al propietario y queda en auditoría.
CREATE OR REPLACE FUNCTION public.admin_moderate_space(p_space_id TEXT, p_action TEXT, p_note TEXT DEFAULT NULL)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  s RECORD;
  v_note TEXT := NULLIF(left(btrim(COALESCE(p_note, '')), 500), '');
  v_result TEXT;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Solo un administrador puede hacer esto'; END IF;
  IF p_action NOT IN ('pause', 'activate', 'delete') THEN RAISE EXCEPTION 'Acción no válida'; END IF;
  SELECT id, owner_id, title, is_furnished, status INTO s FROM public.spaces WHERE id = p_space_id;
  IF NOT FOUND OR s.status = 'deleted' THEN RAISE EXCEPTION 'La publicación no existe o ya fue eliminada'; END IF;
  IF p_action <> 'activate' AND v_note IS NULL THEN RAISE EXCEPTION 'Indica el motivo: el propietario lo verá'; END IF;

  IF p_action = 'pause' THEN
    UPDATE public.spaces SET status = 'paused' WHERE id = s.id;
    v_result := 'paused';
    PERFORM public.notify_user(s.owner_id, 'Pausamos tu espacio',
      '«' || s.title || '» ya no aparece en el catálogo. Motivo: ' || v_note || '. Escríbenos desde Ayuda y soporte si tienes dudas.', 'warning', '/owner');
  ELSIF p_action = 'activate' THEN
    IF s.is_furnished AND NOT public.owner_tax_compliant(s.owner_id) THEN
      RAISE EXCEPTION 'Es amoblado y el propietario no acredita inicio de actividades al día: revisa su carpeta tributaria';
    END IF;
    UPDATE public.spaces SET status = 'active', is_verified = true WHERE id = s.id;
    v_result := 'active';
    PERFORM public.notify_user(s.owner_id, 'Tu espacio está publicado de nuevo',
      '«' || s.title || '» vuelve a aparecer en Spotly.' || COALESCE(' Mensaje de administración: ' || v_note, ''), 'success', '/owner');
  ELSE
    v_result := public.owner_delete_space(s.id);
    PERFORM public.notify_user(s.owner_id, 'Eliminamos tu espacio',
      '«' || s.title || '» fue eliminado por administración. Motivo: ' || v_note || '.', 'error', '/owner');
  END IF;

  PERFORM public.write_audit('ADMIN_SPACE_MODERATED', 'security', auth.uid()::text,
    jsonb_build_object('spaceId', s.id, 'title', s.title, 'action', p_action, 'note', v_note));
  RETURN v_result;
END;
$$;

-- Anticipo de IVA en la liquidación: si el propietario no acredita cumplimiento en el
-- semestre vigente y el arriendo está afecto a IVA (amoblado), se retiene el anticipo
-- (tasa en platform_settings, máximo 19 % del neto) y se descuenta del depósito.
ALTER TABLE public.owner_payouts
  ADD COLUMN IF NOT EXISTS iva_withheld_clp NUMERIC(12,0) NOT NULL DEFAULT 0 CHECK (iva_withheld_clp >= 0),
  ADD COLUMN IF NOT EXISTS iva_withheld_rate NUMERIC(5,4);
ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS iva_withholding_rate NUMERIC(5,4) NOT NULL DEFAULT 0.19
    CHECK (iva_withholding_rate >= 0 AND iva_withholding_rate <= 0.19);

CREATE OR REPLACE FUNCTION public.owner_payouts_iva_withholding()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r public.reservations;
  v_rate NUMERIC;
  v_net NUMERIC;
BEGIN
  SELECT * INTO r FROM public.reservations WHERE id = NEW.reservation_id;
  IF NOT FOUND OR COALESCE(r.rent_iva_clp, 0) <= 0 OR public.owner_tax_compliant(NEW.owner_id) THEN
    RETURN NEW;
  END IF;
  SELECT COALESCE(iva_withholding_rate, 0.19) INTO v_rate FROM public.platform_settings LIMIT 1;
  v_rate := LEAST(COALESCE(v_rate, 0.19), 0.19);
  v_net := r.subtotal_clp - r.rent_iva_clp;
  NEW.iva_withheld_rate := v_rate;
  NEW.iva_withheld_clp := LEAST(round(v_net * v_rate), NEW.amount_clp);
  NEW.amount_clp := NEW.amount_clp - NEW.iva_withheld_clp;
  PERFORM public.write_audit('TAX_IVA_WITHHELD', 'warning', NEW.owner_id::text,
    jsonb_build_object('reservationId', NEW.reservation_id, 'withheldClp', NEW.iva_withheld_clp, 'rate', v_rate));
  PERFORM public.notify_user(NEW.owner_id, 'Anticipo de IVA retenido',
    format('No acreditaste cumplimiento tributario este semestre: de tu arriendo "%s" se retuvieron %s como anticipo de IVA (Ley 21.713). Puedes imputarlo en tu declaración de IVA.',
      r.space_title, to_char(NEW.iva_withheld_clp, 'FM999G999G999')),
    'warning', '/owner');
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS owner_payouts_iva_withholding ON public.owner_payouts;
CREATE TRIGGER owner_payouts_iva_withholding
  BEFORE INSERT ON public.owner_payouts
  FOR EACH ROW EXECUTE FUNCTION public.owner_payouts_iva_withholding();

-- Nómina para el SII: situación de cada propietario, declaraciones de no obligado y
-- anticipos de IVA retenidos (para el F29). review_due = carpeta de más de 90 días.
CREATE OR REPLACE FUNCTION public.admin_tax_roster(p_from DATE DEFAULT NULL, p_to DATE DEFAULT NULL)
RETURNS TABLE (
  user_id UUID, full_name TEXT, rut TEXT, email TEXT,
  has_activity BOOLEAN, up_to_date BOOLEAN, exempt_declared BOOLEAN,
  checked_at TIMESTAMPTZ, review_due BOOLEAN, certificate_status TEXT, spaces_count BIGINT, furnished_count BIGINT,
  withheld_clp NUMERIC
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Solo un administrador puede hacer esto'; END IF;
  RETURN QUERY
  SELECT p.id, p.full_name, p.rut, p.email,
         COALESCE(t.has_activity, false), COALESCE(t.up_to_date, false), COALESCE(t.exempt_declared, false),
         t.checked_at,
         (t.user_id IS NULL OR COALESCE(t.certificate_uploaded_at, t.checked_at) + interval '90 days' <= now()),
         COALESCE(t.review_status, 'none'),
         (SELECT count(*) FROM public.spaces s WHERE s.owner_id = p.id AND s.status <> 'deleted'),
         (SELECT count(*) FROM public.spaces s WHERE s.owner_id = p.id AND s.status <> 'deleted' AND s.is_furnished),
         COALESCE((SELECT sum(op.iva_withheld_clp) FROM public.owner_payouts op
                   WHERE op.owner_id = p.id
                     AND (p_from IS NULL OR op.created_at >= p_from)
                     AND (p_to IS NULL OR op.created_at < p_to + 1)), 0)
  FROM public.profiles p
  LEFT JOIN public.tax_status t ON t.user_id = p.id
  WHERE p.role = 'owner' OR EXISTS (SELECT 1 FROM public.spaces s WHERE s.owner_id = p.id)
  ORDER BY p.full_name;
END;
$$;


-- ==============================================================================
-- 8. SEGURIDAD POR FILAS (RLS): cada usuario solo ve y modifica lo suyo
-- ==============================================================================
ALTER TABLE public.profiles          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.spaces            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.discount_codes    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reservations      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.contracts         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_logs        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.disputes          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.visit_requests    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kyc_verifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.login_attempts    ENABLE ROW LEVEL SECURITY;  -- sin políticas: solo backend
ALTER TABLE public.wallet_cards      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.favorites         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reviews           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_reports      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.space_views       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.space_blocks      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.owner_payouts     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_refunds   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_consents     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.support_tickets   ENABLE ROW LEVEL SECURITY;

-- ---------- profiles ----------
-- El alta la hace el disparador desde auth.users (no hay política de INSERT).
CREATE POLICY "Lectura de perfil propio o administrador"
  ON public.profiles FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) = id OR (SELECT public.is_admin()));
CREATE POLICY "Actualización de perfil propio o admin"
  ON public.profiles FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = id OR (SELECT public.is_admin()))
  WITH CHECK ((SELECT auth.uid()) = id OR (SELECT public.is_admin()));

-- ---------- spaces ----------
CREATE POLICY "Lectura pública de espacios activos"
  ON public.spaces FOR SELECT TO anon, authenticated
  USING (status = 'active' OR (SELECT auth.uid()) = owner_id OR (SELECT public.is_admin()));
CREATE POLICY "Propietarios pueden crear espacios"
  ON public.spaces FOR INSERT TO authenticated
  WITH CHECK (
    (SELECT public.is_admin()) OR (
      (SELECT auth.uid()) = owner_id AND EXISTS (
        SELECT 1 FROM public.profiles p WHERE p.id = (SELECT auth.uid()) AND p.role = 'owner'
      )
    )
  );
CREATE POLICY "Propietarios pueden actualizar sus espacios"
  ON public.spaces FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = owner_id OR (SELECT public.is_admin()))
  WITH CHECK (
    (SELECT public.is_admin()) OR (
      (SELECT auth.uid()) = owner_id AND EXISTS (
        SELECT 1 FROM public.profiles p WHERE p.id = (SELECT auth.uid()) AND p.role = 'owner'
      )
    )
  );
CREATE POLICY "Propietarios pueden eliminar sus espacios"
  ON public.spaces FOR DELETE TO authenticated
  USING ((SELECT auth.uid()) = owner_id OR (SELECT public.is_admin()));

-- ---------- discount_codes (la validación pública se hace con compute_discount) ----------
CREATE POLICY "Administración de códigos de descuento"
  ON public.discount_codes FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

-- ---------- reservations ----------
CREATE POLICY "Partes de la reserva o admin pueden verla"
  ON public.reservations FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) = tenant_id OR (SELECT auth.uid()) = owner_id OR (SELECT public.is_admin()));
CREATE POLICY "Inquilinos pueden solicitar reservas"
  ON public.reservations FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = tenant_id OR (SELECT public.is_admin()));
CREATE POLICY "Partes o admin pueden actualizar estado de reserva"
  ON public.reservations FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = tenant_id OR (SELECT auth.uid()) = owner_id OR (SELECT public.is_admin()))
  WITH CHECK ((SELECT auth.uid()) = tenant_id OR (SELECT auth.uid()) = owner_id OR (SELECT public.is_admin()));

-- ---------- contracts (inmutables tras la firma) ----------
CREATE POLICY "Partes de contrato o admin pueden leerlo"
  ON public.contracts FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin()) OR EXISTS (
      SELECT 1 FROM public.reservations r
      WHERE r.id = contracts.reservation_id
        AND (r.tenant_id = (SELECT auth.uid()) OR r.owner_id = (SELECT auth.uid()))
    )
  );
CREATE POLICY "Inserción de contratos"
  ON public.contracts FOR INSERT TO authenticated
  WITH CHECK (
    (SELECT public.is_admin()) OR EXISTS (
      SELECT 1 FROM public.reservations r
      WHERE r.id = reservation_id
        AND (r.tenant_id = (SELECT auth.uid()) OR r.owner_id = (SELECT auth.uid()))
    )
  );

-- ---------- audit_logs (solo lectura; se escribe únicamente desde el servidor) ----------
CREATE POLICY "Lectura de auditoría propia o admin"
  ON public.audit_logs FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid())::text OR (SELECT public.is_admin()));

-- ---------- disputes ----------
CREATE POLICY "Partes de disputa o admin pueden leerla"
  ON public.disputes FOR SELECT TO authenticated
  USING (tenant_id = (SELECT auth.uid()) OR owner_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Creación de disputas"
  ON public.disputes FOR INSERT TO authenticated
  WITH CHECK (
    (SELECT public.is_admin()) OR
    EXISTS (
      SELECT 1 FROM public.reservations r
      WHERE r.id = reservation_id
        AND (r.tenant_id = (SELECT auth.uid()) OR r.owner_id = (SELECT auth.uid()))
    )
  );
CREATE POLICY "Resolución de disputas por admin"
  ON public.disputes FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

-- ---------- visit_requests ----------
CREATE POLICY "Partes de visita pueden ver la solicitud"
  ON public.visit_requests FOR SELECT TO authenticated
  USING (tenant_id = (SELECT auth.uid()) OR owner_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Creación de solicitud de visita"
  ON public.visit_requests FOR INSERT TO authenticated
  WITH CHECK (tenant_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Actualización de visita"
  ON public.visit_requests FOR UPDATE TO authenticated
  USING (tenant_id = (SELECT auth.uid()) OR owner_id = (SELECT auth.uid()) OR (SELECT public.is_admin()))
  WITH CHECK (tenant_id = (SELECT auth.uid()) OR owner_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));

-- ---------- notifications ----------
CREATE POLICY "Notificaciones propias"
  ON public.notifications FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
CREATE POLICY "Crear notificaciones propias"
  ON public.notifications FOR INSERT TO authenticated WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY "Marcar notificaciones propias"
  ON public.notifications FOR UPDATE TO authenticated
  USING (user_id = (SELECT auth.uid())) WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY "Eliminar notificaciones propias"
  ON public.notifications FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));

-- ---------- kyc_verifications ----------
CREATE POLICY "KYC propio o admin"
  ON public.kyc_verifications FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));

-- ---------- wallet_cards (escrituras solo desde /api/wallet) ----------
CREATE POLICY "Tarjetas propias"
  ON public.wallet_cards FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

-- ---------- payments (escritos solo por el backend) ----------
CREATE POLICY "Pagos visibles para las partes o admin"
  ON public.payments FOR SELECT TO authenticated
  USING (
    tenant_id = (SELECT auth.uid()) OR (SELECT public.is_admin()) OR EXISTS (
      SELECT 1 FROM public.reservations r WHERE r.id = payments.reservation_id AND r.owner_id = (SELECT auth.uid())
    )
  );

-- ---------- favorites ----------
CREATE POLICY "Favoritos propios"
  ON public.favorites FOR ALL TO authenticated
  USING (user_id = (SELECT auth.uid())) WITH CHECK (user_id = (SELECT auth.uid()));

-- ---------- reviews ----------
CREATE POLICY "Valoraciones públicas"
  ON public.reviews FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY "Arrendatario valora reservas finalizadas"
  ON public.reviews FOR INSERT TO authenticated
  WITH CHECK (
    tenant_id = (SELECT auth.uid()) AND EXISTS (
      SELECT 1 FROM public.reservations r
      WHERE r.id = reservation_id
        AND r.tenant_id = (SELECT auth.uid())
        AND r.space_id = reviews.space_id
        AND (r.status = 'completed' OR (r.status = 'confirmed' AND r.end_date <= public.chile_today()))
    )
  );
CREATE POLICY "Autor o propietario editan la valoración"
  ON public.reviews FOR UPDATE TO authenticated
  USING (
    tenant_id = (SELECT auth.uid()) OR (SELECT public.is_admin()) OR EXISTS (
      SELECT 1 FROM public.spaces s WHERE s.id = reviews.space_id AND s.owner_id = (SELECT auth.uid()))
  );
CREATE POLICY "Autor o admin eliminan la valoración"
  ON public.reviews FOR DELETE TO authenticated
  USING (tenant_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));

-- ---------- user_reports ----------
CREATE POLICY "Crear reportes propios"
  ON public.user_reports FOR INSERT TO authenticated
  WITH CHECK (reporter_id = (SELECT auth.uid()) AND status = 'open');
CREATE POLICY "Ver reportes propios o admin"
  ON public.user_reports FOR SELECT TO authenticated
  USING (reporter_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Gestionar reportes admin"
  ON public.user_reports FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

-- ---------- space_views ----------
CREATE POLICY "Registrar visita al detalle"
  ON public.space_views FOR INSERT TO anon, authenticated
  WITH CHECK (
    (viewer_id IS NULL OR viewer_id = (SELECT auth.uid()))
    AND EXISTS (SELECT 1 FROM public.spaces s WHERE s.id = space_id AND s.status = 'active')
  );
CREATE POLICY "Visitas visibles para admin"
  ON public.space_views FOR SELECT TO authenticated USING ((SELECT public.is_admin()));

-- ---------- space_blocks (el calendario público usa get_space_occupancy) ----------
CREATE POLICY "Propietario gestiona sus bloqueos"
  ON public.space_blocks FOR ALL TO authenticated
  USING (owner_id = (SELECT auth.uid()) OR (SELECT public.is_admin()))
  WITH CHECK (owner_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));

-- ---------- owner_payouts (los escribe el sistema; los paga admin) ----------
CREATE POLICY "Liquidaciones propias o admin"
  ON public.owner_payouts FOR SELECT TO authenticated
  USING (owner_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Admin gestiona liquidaciones"
  ON public.owner_payouts FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

-- ---------- payment_refunds (los escribe solo el backend) ----------
CREATE POLICY "Reembolsos visibles para las partes o admin"
  ON public.payment_refunds FOR SELECT TO authenticated
  USING (
    (SELECT public.is_admin()) OR EXISTS (
      SELECT 1 FROM public.reservations r
      WHERE r.id = payment_refunds.reservation_id
        AND (r.tenant_id = (SELECT auth.uid()) OR r.owner_id = (SELECT auth.uid()))
    )
  );

-- ---------- user_consents ----------
CREATE POLICY "Consentimientos propios o admin"
  ON public.user_consents FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Registrar consentimiento propio"
  ON public.user_consents FOR INSERT TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()));

-- ---------- support_tickets ----------
CREATE POLICY "Tickets propios o admin"
  ON public.support_tickets FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY "Actualizar ticket propio o admin"
  ON public.support_tickets FOR UPDATE TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT public.is_admin()))
  WITH CHECK (user_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));

-- ==============================================================================
-- 9. STORAGE: BUCKETS Y POLÍTICAS (carpeta por usuario)
-- ==============================================================================
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES
  ('spaces',         'spaces',         true,  10485760, ARRAY['image/jpeg','image/png','image/webp','image/avif']),
  ('kyc-documents',  'kyc-documents',  false, 10485760, ARRAY['image/jpeg','image/png','application/pdf']),
  ('kyc-biometrics', 'kyc-biometrics', false, 10485760, ARRAY['image/jpeg','image/png','image/webp']),
  ('contracts',      'contracts',      false, 10485760, ARRAY['application/pdf','image/png','text/plain']),
  ('tax-certificates', 'tax-certificates', false, 5242880, ARRAY['application/pdf','image/jpeg','image/png'])
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Elimina políticas anteriores de Spotly en storage.objects (nombres actuales y antiguos).
DO $$
DECLARE
  pol TEXT;
BEGIN
  FOREACH pol IN ARRAY ARRAY[
    'Lectura pública de fotos de espacios',
    'Usuarios autenticados pueden subir fotos de espacios', 'Dueños suben fotos de sus espacios',
    'Dueños o admins pueden modificar fotos de espacios', 'Dueños modifican fotos de sus espacios',
    'Dueños o admins pueden eliminar fotos de espacios', 'Dueños eliminan fotos de sus espacios',
    'Acceso a documentos KYC propios o admin', 'Subida de documentos KYC propios',
    'Actualización de documentos KYC propios',
    'Acceso a biometría propia o admin', 'Subida de biometría propia', 'Actualización de biometría propia',
    'Acceso a contratos propios o admin', 'Subida de contratos por usuarios autenticados',
    'Carpeta tributaria propia o admin', 'Subida de carpeta tributaria propia'
  ] LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON storage.objects', pol);
  END LOOP;
END $$;

-- ---------- spaces (fotos públicas): {user_id}/... ----------
CREATE POLICY "Lectura pública de fotos de espacios"
  ON storage.objects FOR SELECT
  USING (bucket_id = 'spaces');
CREATE POLICY "Dueños suben fotos de sus espacios"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'spaces' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);
CREATE POLICY "Dueños modifican fotos de sus espacios"
  ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'spaces' AND ((storage.foldername(name))[1] = (SELECT auth.uid())::text OR (SELECT public.is_admin())))
  WITH CHECK (bucket_id = 'spaces' AND ((storage.foldername(name))[1] = (SELECT auth.uid())::text OR (SELECT public.is_admin())));
CREATE POLICY "Dueños eliminan fotos de sus espacios"
  ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'spaces' AND ((storage.foldername(name))[1] = (SELECT auth.uid())::text OR (SELECT public.is_admin())));

-- ---------- kyc-documents (privado): {user_id}/... ----------
CREATE POLICY "Acceso a documentos KYC propios o admin"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'kyc-documents' AND ((storage.foldername(name))[1] = (SELECT auth.uid())::text OR (SELECT public.is_admin())));
CREATE POLICY "Subida de documentos KYC propios"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'kyc-documents' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);
CREATE POLICY "Actualización de documentos KYC propios"
  ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'kyc-documents' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text)
  WITH CHECK (bucket_id = 'kyc-documents' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);

-- ---------- kyc-biometrics (privado): {user_id}/... ----------
CREATE POLICY "Acceso a biometría propia o admin"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'kyc-biometrics' AND ((storage.foldername(name))[1] = (SELECT auth.uid())::text OR (SELECT public.is_admin())));
CREATE POLICY "Subida de biometría propia"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'kyc-biometrics' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);
CREATE POLICY "Actualización de biometría propia"
  ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'kyc-biometrics' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text)
  WITH CHECK (bucket_id = 'kyc-biometrics' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);

-- ---------- tax-certificates (privado): {user_id}/... ----------
CREATE POLICY "Carpeta tributaria propia o admin"
  ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'tax-certificates' AND ((storage.foldername(name))[1] = (SELECT auth.uid())::text OR (SELECT public.is_admin())));
CREATE POLICY "Subida de carpeta tributaria propia"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'tax-certificates' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);

-- ---------- contracts (privado): {reservation_id}/... ----------
CREATE POLICY "Acceso a contratos propios o admin"
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'contracts'
    AND ((SELECT public.is_admin()) OR EXISTS (
      SELECT 1 FROM public.reservations r
      WHERE r.id = (storage.foldername(name))[1]
        AND (r.tenant_id = (SELECT auth.uid()) OR r.owner_id = (SELECT auth.uid()))
    ))
  );
CREATE POLICY "Subida de contratos por usuarios autenticados"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'contracts'
    AND ((SELECT public.is_admin()) OR EXISTS (
      SELECT 1 FROM public.reservations r
      WHERE r.id = (storage.foldername(name))[1]
        AND (r.tenant_id = (SELECT auth.uid()) OR r.owner_id = (SELECT auth.uid()))
    ))
  );

-- ==============================================================================
-- 10. PERMISOS (mínimo privilegio, RNF-06)
-- ==============================================================================
-- Punto de partida: los clientes (anon, authenticated) no tienen ningún permiso.
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.platform_settings TO anon, authenticated;   -- comisiones vigentes (públicas)
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

-- Visitantes sin sesión: catálogo (sin RUT ni dirección exacta), valoraciones y
-- registro de visitas al detalle.
GRANT SELECT (
  id, owner_id, owner_name, owner_verified, title, description, category,
  space_environment, rental_modality, enabled_modalities, price_unit, commune, region,
  price_per_day, price_per_hour, price_per_month, capacity, surface_m2, amenities,
  rules, opening_hours, security_deposit, images, is_verified, status, rating,
  reviews_count, min_booking_days, min_booking_hours, instant_booking, created_at, updated_at,
  is_furnished
) ON public.spaces TO anon, authenticated;
-- avaluo_fiscal_clp es dato tributario del propietario: solo lo leen él y el
-- administrador, con get_spaces_private_details().
GRANT SELECT ON public.reviews TO anon;
GRANT INSERT (space_id, viewer_id) ON public.space_views TO anon, authenticated;

-- Usuarios con sesión (RLS limita las filas a las propias).
GRANT SELECT ON public.profiles TO authenticated;
GRANT UPDATE (
  full_name, first_names, surnames, email, rut, phone, avatar_url, gender, birth_date,
  role, owner_terms_accepted, owner_application_date, verification_status,
  kyc_rejection_reason, kyc_data, commune, city
) ON public.profiles TO authenticated;
GRANT INSERT, UPDATE, DELETE ON public.spaces TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.reservations TO authenticated;
GRANT SELECT, INSERT ON public.contracts TO authenticated;
GRANT SELECT ON public.audit_logs TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.disputes TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.visit_requests TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.notifications TO authenticated;
GRANT SELECT ON public.kyc_verifications TO authenticated;
GRANT SELECT ON public.payments TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.bank_accounts TO authenticated;   -- RLS: solo la propia (admin lee)
GRANT SELECT ON public.refund_transfers TO authenticated;                        -- RLS: propias o admin
GRANT SELECT ON public.tax_documents TO authenticated;                          -- RLS: destinatario o admin (simulados)
GRANT SELECT ON public.tax_status TO authenticated;                             -- RLS: propia o admin
GRANT SELECT (id, user_id, status, card_type, card_last4, is_default, created_at)
  ON public.wallet_cards TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.favorites TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.reviews TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.user_reports TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.discount_codes TO authenticated;
GRANT SELECT ON public.space_views TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.space_blocks TO authenticated;
GRANT SELECT ON public.owner_payouts TO authenticated;
GRANT UPDATE (status, transfer_reference, paid_at) ON public.owner_payouts TO authenticated;  -- RLS: solo admin
GRANT SELECT ON public.payment_refunds TO authenticated;
GRANT SELECT ON public.user_consents TO authenticated;
GRANT INSERT (user_id, document, version, accepted) ON public.user_consents TO authenticated;
GRANT SELECT ON public.support_tickets TO authenticated;
GRANT UPDATE (status, admin_reply) ON public.support_tickets TO authenticated;
-- login_attempts: sin permisos para clientes.

-- Backend (service_role): acceso completo; lo usan solo las funciones de /api.
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;

-- Funciones: ninguna es ejecutable por clientes salvo las listadas.
DO $$
DECLARE
  f RECORD;
BEGIN
  FOR f IN
    SELECT p.oid::regprocedure AS signature
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f.signature);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f.signature);
  END LOOP;
END $$;

-- Usadas por las políticas, valores por defecto e índices (deben ser ejecutables por el rol del usuario).
GRANT EXECUTE ON FUNCTION public.is_admin() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.chile_today() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.generate_id(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.normalize_rut(TEXT) TO anon, authenticated;
-- Varios triggers (contratos, consentimientos, auditoría) corren con el rol del
-- usuario y llaman a estas funciones auxiliares.
-- Lo mismo para la auditoría y la guarda de inmutabilidad de contratos. Solo
-- leen la propia sesión/petición: concederlas no da acceso a datos.
GRANT EXECUTE ON FUNCTION public.request_ip() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.request_user_agent() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_trusted_context() TO anon, authenticated;
-- RPC públicas de la aplicación.
-- check_signup_availability y auth_account_status solo las usa el backend (/api/auth):
-- no se exponen al navegador para que nadie pueda averiguar qué correos o RUT existen.
GRANT EXECUTE ON FUNCTION public.get_space_occupancy(TEXT) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.owner_delete_space(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.compute_discount(TEXT, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_spaces_private_details() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_kpis(INTEGER) TO authenticated;                     -- valida is_admin()
GRANT EXECUTE ON FUNCTION public.admin_set_user_suspension(UUID, BOOLEAN, TEXT) TO authenticated; -- valida is_admin()
GRANT EXECUTE ON FUNCTION public.admin_anonymize_user(UUID, TEXT) TO authenticated;              -- valida is_admin()
GRANT EXECUTE ON FUNCTION public.expire_my_unanswered_requests() TO authenticated;      -- solo las del usuario
GRANT EXECUTE ON FUNCTION public.period_range(DATE, DATE, INTEGER, INTEGER) TO anon, authenticated;
-- Comisiones, liquidaciones, ganancias y auditoría (las admin_* validan is_admin()).
GRANT EXECUTE ON FUNCTION public.complete_my_finished_reservations() TO authenticated;     -- solo las del usuario
GRANT EXECUTE ON FUNCTION public.admin_mark_payout_paid(TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_update_platform_settings(NUMERIC, NUMERIC, DATE, INTEGER) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_finance_report(DATE, DATE) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_verify_audit_chain() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_audit_search(TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT, TEXT, INTEGER, INTEGER) TO authenticated;
-- Depósitos de los martes y devoluciones por transferencia (validan is_admin() o el servidor).
GRANT EXECUTE ON FUNCTION public.next_payout_tuesday(DATE) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_payout_week(DATE) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_pay_owner_week(UUID, DATE, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_refund_transfers() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_mark_refund_transfer_paid(TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.request_refund_transfer(TEXT, TEXT) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.submit_tax_certificate(TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_reject_tax_certificate(UUID, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.declare_tax_exemption() TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_tax_roster(DATE, DATE) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_set_tax_status(UUID, BOOLEAN, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_review_space(TEXT, BOOLEAN, TEXT, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_moderate_space(TEXT, TEXT, TEXT) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_run_due_payouts() TO authenticated;                   -- valida is_admin()
GRANT EXECUTE ON FUNCTION public.admin_payout_auto_status() TO authenticated;                -- valida is_admin()
GRANT EXECUTE ON FUNCTION public.submit_support_ticket(TEXT, TEXT, TEXT, TEXT, TEXT, TEXT) TO anon, authenticated;  -- formulario de contacto
GRANT EXECUTE ON FUNCTION public.tax_certificate_valid_until(UUID) TO authenticated;

-- ==============================================================================
-- 11. TIEMPO REAL
-- ==============================================================================
-- a) Campana de notificaciones: postgres_changes sobre notifications (filtrado
--    por user_id y protegido por RLS).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'notifications'
     ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications;
  END IF;
END $$;

-- b) Avisos de cambio con carga mínima (Realtime Broadcast desde la base).
--    En vez de publicar filas completas (que podrían saltarse los permisos por
--    columna, p. ej. owner_rut y address), cada cambio envía solo
--    { table, op } a los temas que corresponden; el navegador vuelve a consultar
--    esa tabla con sus consultas normales (RLS + permisos por columna).
--    Temas:  catalog        → cambios del catálogo de espacios (todos)
--            space:<id>     → reservas y bloqueos de un espacio (calendario público)
--            user:<uuid>    → lo que afecta a ese usuario (arrendatario o propietario)
--            admin          → todo, solo para administradores
CREATE FUNCTION public.broadcast_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row JSONB;
  v_tenant TEXT;
  v_owner TEXT;
  v_space TEXT;
  v_topics TEXT[];
  v_topic TEXT;
BEGIN
  IF to_regprocedure('realtime.send(jsonb,text,text,boolean)') IS NULL THEN
    RETURN NULL;
  END IF;

  v_row := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
  v_tenant := v_row->>'tenant_id';
  v_owner := v_row->>'owner_id';
  v_space := v_row->>'space_id';

  -- contracts y payments no guardan ambos participantes: se toman de la reserva.
  IF TG_TABLE_NAME IN ('contracts', 'payments') AND v_row ? 'reservation_id' THEN
    SELECT COALESCE(v_tenant, r.tenant_id::text), COALESCE(v_owner, r.owner_id::text), COALESCE(v_space, r.space_id)
      INTO v_tenant, v_owner, v_space
    FROM public.reservations r
    WHERE r.id = v_row->>'reservation_id';
  END IF;

  v_topics := CASE TG_TABLE_NAME
    WHEN 'spaces' THEN ARRAY['catalog']
    WHEN 'profiles' THEN ARRAY['user:' || (v_row->>'id'), 'admin']
    WHEN 'reservations' THEN ARRAY['user:' || v_tenant, 'user:' || v_owner, 'space:' || v_space, 'admin']
    WHEN 'space_blocks' THEN ARRAY['user:' || v_owner, 'space:' || v_space, 'admin']
    ELSE ARRAY['user:' || v_tenant, 'user:' || v_owner, 'admin']
  END;

  FOREACH v_topic IN ARRAY COALESCE((SELECT array_agg(DISTINCT t) FROM unnest(v_topics) t WHERE t IS NOT NULL), '{}') LOOP
    PERFORM realtime.send(jsonb_build_object('table', TG_TABLE_NAME, 'op', TG_OP), 'change', v_topic, true);
  END LOOP;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  -- Un aviso fallido nunca debe impedir guardar el dato.
  RETURN NULL;
END;
$$;

DO $$
DECLARE
  t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['spaces', 'reservations', 'contracts', 'payments', 'disputes', 'visit_requests', 'profiles', 'space_blocks'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS zz_broadcast_change ON public.%I', t);
    EXECUTE format(
      'CREATE TRIGGER zz_broadcast_change AFTER INSERT OR UPDATE OR DELETE ON public.%I '
      'FOR EACH ROW EXECUTE FUNCTION public.broadcast_change()', t);
  END LOOP;
END $$;

-- Quién puede escuchar cada tema (canales privados de Realtime).
DO $$
BEGIN
  IF to_regclass('realtime.messages') IS NOT NULL THEN
    DROP POLICY IF EXISTS spotly_realtime_read ON realtime.messages;
    CREATE POLICY spotly_realtime_read ON realtime.messages
      FOR SELECT TO anon, authenticated
      USING (
        realtime.messages.extension = 'broadcast'
        AND (
          (SELECT realtime.topic()) = 'catalog'
          OR (SELECT realtime.topic()) LIKE 'space:%'
          OR (SELECT realtime.topic()) = 'user:' || (SELECT auth.uid())::text
          OR ((SELECT realtime.topic()) = 'admin' AND (SELECT public.is_admin()))
        )
      );
  END IF;
END $$;

-- ==============================================================================
-- 11b. MANTENIMIENTO AUTOMÁTICO (pg_cron, si está disponible)
-- ==============================================================================
-- Cada 5 minutos libera retenciones de pago vencidas y purga datos caducados.
-- Si pg_cron no está habilitado (Database → Extensions), se omite sin abortar.
DO $$
BEGIN
  CREATE EXTENSION IF NOT EXISTS pg_cron;
  PERFORM cron.schedule('spotly-maintenance', '*/5 * * * *', 'SELECT public.run_maintenance()');
  -- Depósito automático: todos los días a las 13:00 UTC (10:00 en Chile con horario de verano,
  -- 09:00 en invierno). Los martes deposita el lote de la semana; los otros días reintenta.
  PERFORM cron.schedule('spotly-payouts', '0 13 * * *', 'SELECT public.run_due_payouts()');
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'pg_cron no disponible (%): ejecuta SELECT public.run_maintenance() desde un job externo', SQLERRM;
END $$;

-- ==============================================================================
-- 12. DATOS INICIALES
-- ==============================================================================
-- Recupera los perfiles de las cuentas Auth que ya existían. Si dos cuentas
-- comparten RUT, el RUT queda solo en la más antigua (el índice único impide
-- duplicados desde ahora).
INSERT INTO public.profiles (
  id, full_name, first_names, surnames, email, rut, phone, gender, birth_date,
  role, owner_terms_accepted, verification_status
)
SELECT
  u.id,
  left(COALESCE(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name', 'Usuario Spotly'), 200),
  left(COALESCE(u.raw_user_meta_data->>'first_names', ''), 120),
  left(COALESCE(u.raw_user_meta_data->>'surnames', ''), 120),
  COALESCE(u.email, u.id::text || '@sin-correo.spotly.cl'),
  CASE WHEN u.rut_rank = 1 THEN left(COALESCE(u.raw_user_meta_data->>'rut', ''), 15) ELSE '' END,
  left(COALESCE(u.raw_user_meta_data->>'phone', ''), 30),
  CASE WHEN u.raw_user_meta_data->>'gender' IN ('masculino', 'femenino', 'no_binario', 'otro', 'prefiero_no_decir')
       THEN u.raw_user_meta_data->>'gender' ELSE 'prefiero_no_decir' END,
  CASE WHEN COALESCE(u.raw_user_meta_data->>'birth_date', '') ~ '^\d{4}-\d{2}-\d{2}$'
       THEN (u.raw_user_meta_data->>'birth_date')::date END,
  CASE WHEN u.raw_user_meta_data->>'role' = 'owner' THEN 'owner' ELSE 'tenant' END,
  COALESCE((u.raw_user_meta_data->>'owner_terms_accepted')::boolean, false),
  'unverified'
FROM (
  SELECT au.*,
         row_number() OVER (
           PARTITION BY COALESCE(public.normalize_rut(au.raw_user_meta_data->>'rut'), au.id::text)
           ORDER BY au.created_at, au.id
         ) AS rut_rank
  FROM auth.users au
) u
ON CONFLICT (id) DO NOTHING;

-- Código de bienvenida del piloto.
INSERT INTO public.discount_codes (code, description, percent_off, max_discount_clp, max_uses)
VALUES ('SPOTLY10', 'Descuento de bienvenida del piloto (10% sobre el arriendo)', 10, 50000, 500);

-- Estadísticas iniciales para el planificador de consultas.
ANALYZE public.profiles;
ANALYZE public.spaces;
ANALYZE public.reservations;

COMMIT;

-- Recarga la caché de esquema de la API (PostgREST) para que vea las tablas nuevas al instante.
NOTIFY pgrst, 'reload schema';

-- ==============================================================================
-- Verificación rápida (opcional, después de ejecutar):
--   SELECT tablename, rowsecurity FROM pg_tables WHERE schemaname = 'public';
--   -- todas deben mostrar rowsecurity = true
-- ==============================================================================
