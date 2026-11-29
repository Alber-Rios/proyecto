-- =============================================================================
-- Eliminar por completo un usuario DE PRUEBA (con sus reservas, pagos y contratos)
-- =============================================================================
-- Por qué existe: Supabase no deja borrar desde Authentication a un usuario que tiene
-- reservas, pagos o liquidaciones ("Database error deleting user"). Es a propósito:
-- con usuarios reales esos registros se deben conservar (contratos, pagos e impuestos).
--
-- Con usuarios REALES no uses este script: usa Admin → Usuarios → «Eliminar cuenta»,
-- que borra sus datos personales y conserva el historial que exige la ley.
--
-- Uso (SQL Editor de Supabase): cambia el correo y presiona Run.
-- Borra: sus reservas (como arrendatario o propietario) con sus pagos, devoluciones,
-- liquidaciones, documentos tributarios y contratos; sus espacios; y su cuenta.
-- =============================================================================
DO $$
DECLARE
  v_email TEXT := 'CORREO_DEL_USUARIO@ejemplo.cl';   -- <-- cambia esto
  v_id UUID;
  v_res TEXT[];
BEGIN
  SELECT id INTO v_id FROM auth.users WHERE lower(email) = lower(v_email);
  IF v_id IS NULL THEN RAISE EXCEPTION 'No existe un usuario con el correo %', v_email; END IF;
  IF EXISTS (SELECT 1 FROM public.profiles WHERE id = v_id AND role = 'admin') THEN
    RAISE EXCEPTION 'Es una cuenta de administración: quítale el rol admin antes de borrarla';
  END IF;

  -- Modo de confianza: desactiva las protecciones de "solo lectura" solo en esta transacción.
  PERFORM set_config('spotly.trusted', 'on', true);

  SELECT array_agg(id) INTO v_res FROM public.reservations WHERE tenant_id = v_id OR owner_id = v_id;
  v_res := COALESCE(v_res, '{}');

  DELETE FROM public.tax_documents     WHERE reservation_id = ANY (v_res);
  DELETE FROM public.payment_refunds   WHERE reservation_id = ANY (v_res);
  DELETE FROM public.refund_transfers  WHERE reservation_id = ANY (v_res) OR tenant_id = v_id;
  DELETE FROM public.owner_payouts     WHERE reservation_id = ANY (v_res) OR owner_id = v_id;
  DELETE FROM public.payments          WHERE reservation_id = ANY (v_res) OR tenant_id = v_id;
  DELETE FROM public.contracts         WHERE reservation_id = ANY (v_res);
  DELETE FROM public.reservations      WHERE id = ANY (v_res);
  DELETE FROM public.spaces            WHERE owner_id = v_id;
  DELETE FROM auth.users               WHERE id = v_id;

  RAISE NOTICE 'Usuario % eliminado junto con % reservas.', v_email, cardinality(v_res);
END $$;
