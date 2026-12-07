import React from 'react';
import { Link } from 'react-router-dom';
import { ExternalLink, FileText, Info } from 'lucide-react';
import { LEGAL_ENTITY } from '../data/legalEntity.ts';

export type LegalDocument = 'notice' | 'terms' | 'privacy' | 'cookies';

const VERSION = 'Versión 2.1 · 7 de diciembre de 2026';

const documentLinks: Array<{ id: LegalDocument; href: string; label: string }> = [
  { id: 'notice', href: '/aviso-legal', label: 'Aviso legal' },
  { id: 'terms', href: '/terminos', label: 'Términos y condiciones' },
  { id: 'privacy', href: '/privacidad', label: 'Política de privacidad' },
  { id: 'cookies', href: '/cookies', label: 'Política de cookies' },
];

const lawLinks = [
  { href: 'https://www.bcn.cl/leychile/navegar?idNorma=61438', label: 'Ley N.º 19.496 sobre protección de los derechos de los consumidores' },
  { href: 'https://www.bcn.cl/leychile/navegar?idNorma=141599', label: 'Ley N.º 19.628 sobre protección de la vida privada' },
  { href: 'https://www.bcn.cl/leychile/Navegar?idNorma=1209272', label: 'Ley N.º 21.719 sobre protección de datos personales' },
  { href: 'https://www.bcn.cl/leychile/navegar?idNorma=196640', label: 'Ley N.º 19.799 sobre documentos y firma electrónica' },
  { href: 'https://www.bcn.cl/leychile/navegar?idNorma=29387', label: 'Ley N.º 18.101 sobre arrendamiento de predios urbanos' },
  { href: 'https://www.bcn.cl/leychile/navegar?idNorma=1165504', label: 'Decreto N.º 6 de 2021, reglamento de comercio electrónico' },
];

const pages: Record<LegalDocument, { title: string; intro: string; summary: string[] }> = {
  notice: {
    title: 'Aviso legal',
    intro: 'Quién está detrás de Spotly, cómo contactarnos y qué puedes hacer con el contenido del sitio.',
    summary: [
      'Spotly es una plataforma que conecta a quienes arriendan espacios con quienes los buscan.',
      'Spotly no es dueño de los espacios: cada propietario responde por su publicación.',
      'Puedes escribirnos desde Ayuda y soporte, tengas cuenta o no.',
    ],
  },
  terms: {
    title: 'Términos y condiciones',
    intro: 'Las reglas para usar Spotly: crear tu cuenta, publicar un espacio, reservar, pagar y cancelar.',
    summary: [
      'Necesitas ser mayor de 18 años y verificar tu identidad para reservar o publicar.',
      'Quien arrienda paga el arriendo + una comisión de 5 % + IVA. El propietario paga una comisión de 10 % + IVA.',
      'Cancelas gratis con 24 horas o más de anticipación. Con menos, solo se cobra la comisión de Spotly.',
      'Spotly deposita al propietario cada martes y emite boleta o factura solo por sus comisiones.',
    ],
  },
  privacy: {
    title: 'Política de privacidad',
    intro: 'Qué datos personales usa Spotly, para qué, con quién los comparte, cuánto tiempo los guarda y cómo ejerces tus derechos.',
    summary: [
      'Solo pedimos los datos necesarios para operar: cuenta, verificación, reservas, pagos y temas tributarios.',
      'Nunca vemos ni guardamos el número completo de tu tarjeta: lo ingresas directo en Transbank.',
      'No vendemos tus datos ni los usamos para publicidad.',
      'Puedes pedir acceso, corrección o eliminación de tus datos desde Ayuda y soporte.',
    ],
  },
  cookies: {
    title: 'Política de cookies',
    intro: 'Qué guarda Spotly en tu navegador y para qué. Usamos solo lo necesario para que el sitio funcione.',
    summary: [
      'Usamos 2 cookies propias, ambas para mantener tu sesión iniciada.',
      'Guardamos algunas preferencias en tu navegador (por ejemplo, el tamaño de letra).',
      'No usamos cookies de publicidad, de analítica ni de redes sociales.',
      'Algunos servicios externos (Google Maps, Google Fonts, Transbank) pueden recibir tu IP al cargar.',
    ],
  },
};

const isPlaceholder = (value: string) => value.trim().startsWith('[') || value.trim() === '';
const entityPending = Object.values(LEGAL_ENTITY).some(isPlaceholder);
const show = (value: string) => (isPlaceholder(value) ? 'Por definir' : value);

const linkClass = 'font-medium text-rose-700 underline underline-offset-2 hover:text-rose-900';

function Section({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <section className="space-y-3 border-b border-slate-200 py-6 last:border-0">
      <h2 className="text-lg font-bold tracking-tight text-slate-900">{title}</h2>
      <div className="space-y-3 text-sm leading-7 text-slate-700">{children}</div>
    </section>
  );
}

function Contact() {
  return (
    <>
      {' '}desde el formulario de <Link to="/support" className={linkClass}>Ayuda y soporte</Link>
      {!isPlaceholder(LEGAL_ENTITY.email) && <> o al correo <strong>{LEGAL_ENTITY.email}</strong></>}
    </>
  );
}

export function LegalPage({ document }: { document: LegalDocument }) {
  const page = pages[document];

  return (
    <main className="mx-auto max-w-4xl px-4 py-6 sm:px-6 sm:py-10">
      <header className="border-b border-slate-200 pb-6">
        <div className="flex items-center gap-3">
          <div className="flex h-11 w-11 items-center justify-center rounded-xl bg-rose-50 text-rose-700">
            <FileText className="h-5 w-5" />
          </div>
          <div>
            <p className="text-xs font-bold tracking-[0.16em] text-rose-700">Información legal · Spotly Chile</p>
            <h1 className="mt-1 text-3xl font-bold tracking-tight text-slate-950 sm:text-4xl">{page.title}</h1>
          </div>
        </div>
        <p className="mt-5 max-w-3xl text-sm leading-relaxed text-slate-600">{page.intro}</p>
        <p className="mt-3 text-xs text-slate-500">{VERSION}</p>
      </header>

      <nav aria-label="Documentos legales" className="my-5 flex flex-wrap gap-2">
        {documentLinks.map((item) => (
          <Link
            key={item.id}
            to={item.href}
            aria-current={document === item.id ? 'page' : undefined}
            className={`rounded-full border px-3.5 py-2 text-xs font-semibold transition ${document === item.id ? 'border-rose-200 bg-rose-50 text-rose-800' : 'border-slate-200 bg-white text-slate-600 hover:border-slate-300 hover:text-slate-900'}`}
          >
            {item.label}
          </Link>
        ))}
      </nav>

      <aside className="mb-6 rounded-2xl border border-rose-100 bg-rose-50/60 p-4 sm:p-5" aria-label="Resumen">
        <p className="flex items-center gap-2 text-sm font-bold text-slate-900">
          <Info className="h-4 w-4 text-rose-700" /> En pocas palabras
        </p>
        <ul className="mt-2 list-disc space-y-1 pl-5 text-sm leading-6 text-slate-700">
          {page.summary.map((line) => <li key={line}>{line}</li>)}
        </ul>
        <p className="mt-3 text-xs text-slate-500">Este resumen ayuda a leer el documento, pero lo que vale es el texto completo.</p>
      </aside>

      <article className="rounded-3xl border border-slate-200 bg-white px-5 py-2 shadow-sm sm:px-8">
        {document === 'notice' && <NoticeContent />}
        {document === 'terms' && <TermsContent />}
        {document === 'privacy' && <PrivacyContent />}
        {document === 'cookies' && <CookiesContent />}
      </article>

      <footer className="mt-7 rounded-2xl bg-slate-100 p-4 text-xs leading-relaxed text-slate-600">
        <p className="font-bold text-slate-800">Normas de referencia</p>
        <ul className="mt-2 flex flex-col gap-2">
          {lawLinks.map((law) => (
            <li key={law.href}>
              <a href={law.href} target="_blank" rel="noreferrer" className="inline-flex items-center gap-1.5 text-blue-700 underline underline-offset-2 hover:text-blue-900">
                {law.label} <ExternalLink className="h-3 w-3" />
              </a>
            </li>
          ))}
        </ul>
      </footer>
    </main>
  );
}

function NoticeContent() {
  return (
    <>
      <Section title="1. Responsable de Spotly">
        <ul className="list-none space-y-1">
          <li><strong>Titular:</strong> {show(LEGAL_ENTITY.name)}</li>
          <li><strong>RUT:</strong> {show(LEGAL_ENTITY.rut)}</li>
          <li><strong>Domicilio:</strong> {show(LEGAL_ENTITY.address)}</li>
          <li><strong>Correo:</strong> {show(LEGAL_ENTITY.email)}</li>
          <li><strong>Teléfono:</strong> {show(LEGAL_ENTITY.phone)}</li>
        </ul>
        {entityPending && (
          <p className="rounded-xl bg-amber-50 px-3 py-2 text-xs text-amber-900">
            Spotly está en etapa de prototipo académico (INACAP). Los datos del responsable se completarán antes de operar con pagos reales. Mientras tanto, puedes escribirnos desde el formulario de <Link to="/support" className={linkClass}>Ayuda y soporte</Link>, sin necesidad de tener cuenta.
          </p>
        )}
      </Section>

      <Section title="2. Qué es Spotly">
        <p>Spotly es una plataforma web que conecta a propietarios que arriendan espacios (oficinas, salas, bodegas, locales, estacionamientos y otros) con personas que los necesitan por hora, por día o por mes.</p>
        <p>Spotly no es dueño de los espacios ni los administra. Cada propietario responde por lo que publica y por el estado del espacio. Spotly revisa y aprueba cada publicación antes de mostrarla, cobra el arriendo por cuenta del propietario y da soporte a ambas partes.</p>
      </Section>

      <Section title="3. Documentos que aplican">
        <p>Al usar Spotly aceptas los <Link to="/terminos" className={linkClass}>términos y condiciones</Link>. Cómo tratamos tus datos está en la <Link to="/privacidad" className={linkClass}>política de privacidad</Link>, y qué guardamos en tu navegador está en la <Link to="/cookies" className={linkClass}>política de cookies</Link>.</p>
      </Section>

      <Section title="4. Propiedad intelectual">
        <p>La marca Spotly, el diseño del sitio, sus textos y su código pertenecen a su titular. Las fotos y descripciones de cada espacio pertenecen a quien las publicó, que declara tener derecho a usarlas y autoriza a Spotly a mostrarlas en la plataforma mientras la publicación esté activa.</p>
        <p>No está permitido copiar, extraer de forma masiva (scraping) ni reutilizar contenido de Spotly sin autorización.</p>
      </Section>

      <Section title="5. Disponibilidad y enlaces">
        <p>Procuramos que Spotly funcione siempre y de forma segura, pero puede haber interrupciones por mantenimiento o fallas de proveedores como Supabase, Vercel o Transbank. Los enlaces a sitios externos (por ejemplo, el SII o ChileAtiende) son de referencia y Spotly no controla su contenido.</p>
      </Section>

      <Section title="6. Reclamos y ley aplicable">
        <p>Este sitio se rige por las leyes de Chile, incluida la Ley N.º 19.496 sobre protección de los derechos de los consumidores. Puedes enviarnos tu consulta o reclamo<Contact />. También puedes acudir al Servicio Nacional del Consumidor (SERNAC) o a los tribunales competentes.</p>
      </Section>
    </>
  );
}

function TermsContent() {
  return (
    <>
      <Section title="1. Qué hace Spotly">
        <p>Spotly es una plataforma que permite publicar espacios, buscarlos, reservarlos, firmar el contrato y pagar en línea. El contrato de arriendo es entre el <strong>propietario</strong> y quien <strong>arrienda</strong>; Spotly actúa como intermediario: revisa las publicaciones, cobra por cuenta del propietario, le deposita lo que le corresponde y da soporte.</p>
        <p>El responsable de Spotly se identifica en el <Link to="/aviso-legal" className={linkClass}>aviso legal</Link>.</p>
      </Section>

      <Section title="2. Tu cuenta">
        <ul className="list-disc space-y-2 pl-5">
          <li>Debes tener 18 años o más. El registro no permite crear cuentas de menores.</li>
          <li>Tus datos deben ser reales y estar al día. Debes confirmar tu correo para activar la cuenta; las cuentas sin confirmar se borran a las 24 horas.</li>
          <li>Cuida tu contraseña. Tras varios intentos fallidos, el inicio de sesión se bloquea por 15 minutos para proteger tu cuenta.</li>
          <li>Para reservar o publicar debes <strong>verificar tu identidad</strong>: foto de tu cédula por ambos lados, una selfie y tu certificado de antecedentes. Un administrador de Spotly revisa estos documentos.</li>
          <li>Para crear la cuenta debes aceptar estos términos y la política de privacidad. Si no los aceptas, igual puedes navegar y ver espacios, pero no reservar ni publicar.</li>
        </ul>
      </Section>

      <Section title="3. Publicar un espacio">
        <ul className="list-disc space-y-2 pl-5">
          <li>Debes ser dueño del espacio o tener autorización para arrendarlo, y contar con los permisos que correspondan.</li>
          <li>La información debe ser real: ubicación, fotos, capacidad, equipamiento, precio, horarios y reglas. Si el espacio está <strong>amoblado</strong>, debes indicarlo, porque cambia el IVA (ver punto 6).</li>
          <li>Cada publicación queda <strong>en revisión</strong> hasta que un administrador la aprueba. El administrador puede aprobarla, pedir cambios, editarla para corregir errores o rechazarla con un motivo.</li>
          <li>Spotly puede pausar, reactivar o eliminar una publicación que incumpla estos términos o la ley. Siempre te avisará el motivo.</li>
          <li>La dirección exacta solo se entrega a quien tiene una reserva confirmada o una visita aceptada.</li>
        </ul>
      </Section>

      <Section title="4. Reservar y pagar">
        <ul className="list-disc space-y-2 pl-5">
          <li>Antes de pagar verás el detalle: arriendo, comisión, IVA, garantía (si aplica) y total.</li>
          <li>Al reservar firmas el contrato en la plataforma y tienes <strong>20 minutos</strong> para pagar. Si no pagas, el horario se libera solo.</li>
          <li>Si el espacio tiene <strong>reserva inmediata</strong>, queda confirmada al pagar. Si no, el propietario debe aceptarla; si no responde antes de la fecha de inicio, se rechaza sola y se te devuelve el 100 %.</li>
          <li>En arriendos mensuales el propietario puede pedir una <strong>garantía</strong>. Se te devuelve al terminar si no hay un reclamo abierto.</li>
          <li>Los pagos se procesan con <strong>Transbank</strong> (Webpay Plus, u Oneclick si guardas una tarjeta en tu billetera). Spotly nunca ve el número completo de tu tarjeta.</li>
        </ul>
        <p className="rounded-xl bg-slate-50 px-3 py-2 text-xs text-slate-600">Mientras Spotly esté en etapa de prototipo, Transbank opera en <strong>ambiente de integración</strong>: no se hacen cobros reales y solo sirven las tarjetas de prueba de Transbank.</p>
      </Section>

      <Section title="5. Cancelaciones y reembolsos">
        <div className="overflow-x-auto">
          <table className="w-full min-w-[480px] border-collapse text-left text-sm">
            <thead>
              <tr className="border-b border-slate-200 text-xs uppercase tracking-wide text-slate-500">
                <th className="py-2 pr-4 font-semibold">Situación</th>
                <th className="py-2 font-semibold">Qué se devuelve</th>
              </tr>
            </thead>
            <tbody className="align-top">
              <tr className="border-b border-slate-100">
                <td className="py-2 pr-4">Cancelas con 24 horas o más de anticipación</td>
                <td className="py-2">Todo: arriendo, garantía y comisión.</td>
              </tr>
              <tr className="border-b border-slate-100">
                <td className="py-2 pr-4">Cancelas con menos de 24 horas</td>
                <td className="py-2">Arriendo y garantía. Se cobra solo la comisión de Spotly con su IVA.</td>
              </tr>
              <tr>
                <td className="py-2 pr-4">El propietario rechaza o cancela</td>
                <td className="py-2">Todo (100 %).</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p>El reembolso vuelve a la misma tarjeta a través de Transbank. Si no se puede, te lo transferimos a la cuenta bancaria que nos indiques. Al cancelar te pediremos el motivo. Tus derechos como consumidor que la ley declara irrenunciables siempre prevalecen sobre estas reglas.</p>
      </Section>

      <Section title="6. Comisiones, depósitos e impuestos">
        <p><strong>Lo que paga quien arrienda:</strong> el arriendo + la comisión de servicio de Spotly (5 % del arriendo) + IVA de esa comisión. Si el espacio es amoblado, el arriendo lleva además 19 % de IVA.</p>
        <p><strong>Lo que recibe el propietario:</strong> el arriendo (con su IVA, si es amoblado) menos la comisión de Spotly (10 % del arriendo) y el IVA de esa comisión. La comisión se cobra desde la primera reserva y queda fija al crear cada reserva. Los descuentos promocionales los paga Spotly y no reducen lo que recibe el propietario.</p>
        <p><strong>Depósitos:</strong> al publicar, el propietario encarga a Spotly cobrar el arriendo en su nombre. Spotly le deposita <strong>cada martes</strong>, en la cuenta bancaria que registre, los arriendos terminados hasta el lunes anterior. Si hay un reclamo abierto, ese monto se retiene hasta resolverlo.</p>
        <p><strong>Documentos tributarios:</strong> Spotly emite boleta o factura solo por sus comisiones. Al propietario con inicio de actividades le emite <strong>factura</strong>, para que pueda usar el IVA de la comisión como crédito fiscal; si no tiene inicio de actividades, le emite <strong>boleta</strong>. Spotly declara y paga mensualmente en su Formulario 29 el IVA de sus comisiones.</p>
        <p><strong>IVA del arriendo amoblado:</strong> lo declara y paga el propietario, que también emite el documento del arriendo. Para publicar espacios amoblados, el propietario debe subir su <strong>carpeta tributaria</strong> del SII; un administrador la revisa y debe renovarse <strong>cada 90 días</strong>. Puede publicar mientras la carpeta está en revisión. Si no acredita estar al día, Spotly retiene en el depósito el anticipo de IVA que exige la Ley N.º 21.713 y se lo informa en su liquidación.</p>
      </Section>

      <Section title="7. Contrato y firma">
        <p>Cada reserva genera un contrato digital de arriendo basado en la Ley N.º 18.101. Tu firma dibujada en pantalla es una <strong>firma electrónica simple</strong> según la Ley N.º 19.799 (no reemplaza una firma electrónica avanzada). Cada contrato queda sellado con una huella digital (SHA-256) que permite comprobar que no fue modificado. Puedes descargarlo cuando quieras desde tus reservas.</p>
      </Section>

      <Section title="8. Reclamos, reseñas y reportes">
        <ul className="list-disc space-y-2 pl-5">
          <li>Si algo sale mal en una reserva, quien arrendó o el propietario puede abrir un <strong>reclamo</strong> desde Ayuda y soporte. Avisamos a la otra parte, lo revisamos con ambas y decidimos sobre la garantía y el depósito.</li>
          <li>Al terminar una reserva puedes dejar una <strong>reseña</strong> con calificación. Debe ser honesta y basada en tu experiencia.</li>
          <li>Puedes <strong>reportar</strong> una publicación o un usuario que incumpla estas reglas.</li>
        </ul>
      </Section>

      <Section title="9. Uso correcto y sanciones">
        <p>No está permitido: publicar contenido falso, ilegal, discriminatorio u ofensivo; suplantar a otra persona; usar fotos que no te pertenecen; ni pagar o cobrar fuera de Spotly una reserva iniciada aquí (quedas sin contrato, garantía, reembolso ni soporte).</p>
        <p>Si incumples estas reglas, Spotly puede <strong>suspender</strong> tu cuenta o <strong>eliminarla</strong>, y siempre te indicará el motivo. Una cuenta no se elimina mientras tenga reservas pendientes o próximas.</p>
      </Section>

      <Section title="10. Cambios y contacto">
        <p>Si cambiamos estos términos de forma importante, te avisaremos antes de que apliquen y quedará registrada la nueva versión. Las reservas ya hechas siguen con las condiciones que aceptaste al hacerlas.</p>
        <p>Consultas y reclamos<Contact />.</p>
      </Section>
    </>
  );
}

function PrivacyContent() {
  return (
    <>
      <Section title="1. Quién es responsable de tus datos">
        <p>El responsable del tratamiento es <strong>{show(LEGAL_ENTITY.name)}</strong>, RUT {show(LEGAL_ENTITY.rut)} (ver <Link to="/aviso-legal" className={linkClass}>aviso legal</Link>). Para cualquier tema de privacidad escríbenos<Contact />.</p>
      </Section>

      <Section title="2. Qué datos usamos">
        <ul className="list-disc space-y-2 pl-5">
          <li><strong>Cuenta:</strong> nombres, apellidos, RUT, correo, teléfono, fecha de nacimiento, género (opcional), comuna y foto de perfil.</li>
          <li><strong>Verificación de identidad:</strong> fotos de tu cédula por ambos lados, una selfie y tu certificado de antecedentes. La selfie es un dato biométrico y los antecedentes son datos sensibles: los tratamos con tu consentimiento expreso y solo para verificar tu identidad.</li>
          <li><strong>Uso del servicio:</strong> espacios publicados (dirección, fotos, precio, horarios), favoritos, visitas, reservas, contratos firmados, cancelaciones y sus motivos, reseñas, reclamos y mensajes a Soporte.</li>
          <li><strong>Pagos:</strong> orden de compra, monto, estado, código de autorización, cuotas y los últimos 4 dígitos de la tarjeta que informa Transbank. Si guardas una tarjeta, el identificador que entrega Transbank. Nunca el número completo ni el código de seguridad.</li>
          <li><strong>Propietarios:</strong> cuenta bancaria para los depósitos, giro, si tienes inicio de actividades y la carpeta tributaria que subas.</li>
          <li><strong>Mensajes a Ayuda y soporte:</strong> nombre, correo, tema y mensaje que nos envías (también sin cuenta), y la IP desde donde lo enviaste, para evitar abusos.</li>
          <li><strong>Seguridad:</strong> dirección IP, navegador y fecha de acciones importantes (inicio de sesión, reservas, pagos, firmas, verificaciones), en un registro que no se puede modificar.</li>
        </ul>
      </Section>

      <Section title="3. Para qué los usamos">
        <ul className="list-disc space-y-2 pl-5">
          <li>Crear tu cuenta, iniciar sesión y verificar que eres quien dices ser.</li>
          <li>Publicar espacios, gestionar reservas, contratos, pagos, reembolsos y depósitos.</li>
          <li>Emitir boletas y facturas y cumplir obligaciones tributarias (SII).</li>
          <li>Resolver reclamos, dar soporte y moderar publicaciones y cuentas.</li>
          <li>Prevenir fraudes y mantener la plataforma segura.</li>
        </ul>
        <p>La base legal es el contrato que aceptas al registrarte, las obligaciones legales y tributarias de Spotly, y tu consentimiento para los datos de verificación. Cada aceptación de términos y políticas queda registrada con su fecha y versión.</p>
        <p><strong>No vendemos tus datos, no los usamos para publicidad y no hacemos perfiles comerciales.</strong></p>
      </Section>

      <Section title="4. Quién puede ver tus datos">
        <ul className="list-disc space-y-2 pl-5">
          <li><strong>Otros usuarios:</strong> ven tu nombre, foto y reseñas. La dirección exacta de un espacio y los datos de contacto solo se comparten entre las partes de una reserva confirmada o de una visita aceptada.</li>
          <li><strong>Administradores de Spotly:</strong> revisan verificaciones, carpetas tributarias y reclamos. En pantalla ven tus datos personales enmascarados (por ejemplo, el RUT parcialmente oculto) y solo los revelan cuando es necesario.</li>
          <li><strong>Proveedores que guardan o procesan datos para Spotly:</strong> Supabase (base de datos, inicio de sesión y archivos), Vercel (alojamiento del sitio) y Transbank (pagos). Pueden alojar datos fuera de Chile y solo los usan para prestar su servicio a Spotly.</li>
          <li><strong>Servicios externos que carga la página:</strong> Google Fonts (tipografías), Google Maps (mapa de ubicación de cada espacio) y Unsplash (fotos de la portada). Para mostrar su contenido, tu navegador se conecta con ellos y reciben tu dirección IP y datos técnicos del navegador, según sus propias políticas de privacidad. Spotly no les envía tu nombre, correo ni otros datos de tu cuenta.</li>
          <li><strong>Autoridades:</strong> el SII u otras autoridades cuando la ley lo exija.</li>
        </ul>
      </Section>

      <Section title="5. Cómo protegemos tus datos">
        <ul className="list-disc space-y-2 pl-5">
          <li>Conexión cifrada (HTTPS) en todo el sitio.</li>
          <li>Cédulas, selfies, contratos y carpetas tributarias se guardan en almacenamiento privado. Solo tú y los administradores pueden abrirlos, mediante enlaces temporales.</li>
          <li>Cada usuario solo puede leer sus propios datos (reglas de acceso en la base de datos).</li>
          <li>La sesión usa cookies protegidas que el código de la página no puede leer (ver <Link to="/cookies" className={linkClass}>política de cookies</Link>).</li>
        </ul>
        <p>Ninguna medida es infalible. Si detectamos un problema de seguridad que afecte tus datos, te avisaremos.</p>
      </Section>

      <Section title="6. Cuánto tiempo los guardamos">
        <div className="overflow-x-auto">
          <table className="w-full min-w-[480px] border-collapse text-left text-sm">
            <thead>
              <tr className="border-b border-slate-200 text-xs uppercase tracking-wide text-slate-500">
                <th className="py-2 pr-4 font-semibold">Dato</th>
                <th className="py-2 font-semibold">Plazo</th>
              </tr>
            </thead>
            <tbody className="align-top">
              <tr className="border-b border-slate-100"><td className="py-2 pr-4">Cuenta sin confirmar el correo</td><td className="py-2">Se borra a las 24 horas.</td></tr>
              <tr className="border-b border-slate-100"><td className="py-2 pr-4">Perfil y verificación</td><td className="py-2">Mientras tengas cuenta. Al eliminarla se borran tus datos personales.</td></tr>
              <tr className="border-b border-slate-100"><td className="py-2 pr-4">Reservas, pagos, contratos, boletas y facturas</td><td className="py-2">Hasta 6 años, por obligaciones tributarias y legales. Al eliminar la cuenta quedan sin tus datos de contacto.</td></tr>
              <tr className="border-b border-slate-100"><td className="py-2 pr-4">Carpeta tributaria</td><td className="py-2">Vale 90 días. Se reemplaza al subir una nueva.</td></tr>
              <tr className="border-b border-slate-100"><td className="py-2 pr-4">Mensajes a Ayuda y soporte</td><td className="py-2">2 años desde que se resuelven.</td></tr>
              <tr className="border-b border-slate-100"><td className="py-2 pr-4">Registro de seguridad</td><td className="py-2">Al menos 12 meses.</td></tr>
              <tr className="border-b border-slate-100"><td className="py-2 pr-4">Notificaciones leídas</td><td className="py-2">180 días.</td></tr>
              <tr><td className="py-2 pr-4">Visitas a publicaciones (estadísticas)</td><td className="py-2">400 días.</td></tr>
            </tbody>
          </table>
        </div>
      </Section>

      <Section title="7. Tus derechos">
        <p>Puedes pedir en cualquier momento <strong>acceso</strong> a tus datos, su <strong>corrección</strong>, su <strong>eliminación</strong>, oponerte a un uso o pedir una copia (portabilidad). Muchos datos los puedes corregir tú mismo en tu <Link to="/profile" className={linkClass}>perfil</Link>. Para el resto, escríbenos<Contact />; te pediremos confirmar tu identidad y responderemos dentro de los plazos legales.</p>
        <p>Si pides eliminar tu cuenta, borramos tu nombre, contacto, documentos de verificación, favoritos, notificaciones y tarjetas guardadas, y pausamos tus espacios. Las reservas, pagos y contratos se conservan sin tus datos de contacto, porque la ley obliga a guardarlos. Si tienes reservas pendientes o próximas, primero deben terminar o cancelarse.</p>
        <p>Hoy rige la Ley N.º 19.628. La Ley N.º 21.719, que la reforma y crea la Agencia de Protección de Datos Personales, comenzará a regir el 15 de octubre de 2027 (fecha fijada por la Ley N.º 21.855). Desde entonces también podrás reclamar ante esa Agencia.</p>
      </Section>

      <Section title="8. Menores de edad y cambios">
        <p>Spotly es solo para mayores de 18 años y el registro no permite cuentas de menores. Si detectas una, avísanos<Contact />.</p>
        <p>Si cambiamos esta política de forma importante, te avisaremos antes de aplicarla.</p>
      </Section>
    </>
  );
}

function CookiesContent() {
  return (
    <>
      <Section title="1. Qué son">
        <p>Las cookies y el almacenamiento local son pequeños datos que un sitio guarda en tu navegador. Spotly los usa <strong>solo para que el sitio funcione</strong>: mantener tu sesión y recordar algunas preferencias.</p>
      </Section>

      <Section title="2. Cookies que usamos">
        <div className="overflow-x-auto">
          <table className="w-full min-w-[520px] border-collapse text-left text-sm">
            <thead>
              <tr className="border-b border-slate-200 text-xs uppercase tracking-wide text-slate-500">
                <th className="py-2 pr-4 font-semibold">Nombre</th>
                <th className="py-2 pr-4 font-semibold">Para qué</th>
                <th className="py-2 font-semibold">Duración</th>
              </tr>
            </thead>
            <tbody className="align-top">
              <tr className="border-b border-slate-100">
                <td className="py-2 pr-4 font-mono text-xs">spotly_rt</td>
                <td className="py-2 pr-4">Mantiene tu sesión iniciada de forma segura.</td>
                <td className="py-2">Hasta cerrar el navegador, o 30 días si marcas «Recordarme».</td>
              </tr>
              <tr>
                <td className="py-2 pr-4 font-mono text-xs">spotly_rm</td>
                <td className="py-2 pr-4">Recuerda si marcaste «Recordarme».</td>
                <td className="py-2">Igual que la anterior.</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p>Ambas son propias de Spotly, se borran al cerrar sesión y están protegidas: viajan solo por conexión cifrada, el código de la página no puede leerlas y no se envían a otros sitios.</p>
      </Section>

      <Section title="3. Preferencias guardadas en tu navegador">
        <ul className="list-disc space-y-2 pl-5">
          <li>Que ya viste el aviso de cookies.</li>
          <li>El tamaño de letra del contrato y algunas preferencias de tus paneles (por ejemplo, gráficos).</li>
          <li>Un borrador de tu reserva y de tu formulario de registro, para que no pierdas lo escrito si sales a leer los términos. El borrador de registro nunca incluye tu contraseña y se borra al terminar.</li>
        </ul>
        <p>Estos datos se quedan en tu navegador; Spotly no los recibe.</p>
      </Section>

      <Section title="4. Lo que no usamos">
        <p>Spotly <strong>no usa</strong> cookies de publicidad, de analítica (como Google Analytics), de redes sociales ni de seguimiento entre sitios. Por eso no te pedimos elegir: todo lo que usamos es necesario para el servicio. Si algún día agregamos cookies no esenciales, te pediremos permiso antes y actualizaremos esta política.</p>
        <p>Hay servicios de terceros que tienen sus propias reglas:</p>
        <ul className="list-disc space-y-2 pl-5">
          <li><strong>Transbank:</strong> al pagar pasas a su página, que puede usar sus propias cookies.</li>
          <li><strong>Google Maps:</strong> el mapa de ubicación de cada espacio se carga desde Google, que puede guardar sus propias cookies en ese recuadro.</li>
          <li><strong>Google Fonts y Unsplash:</strong> entregan las tipografías y algunas fotos. No guardan cookies, pero reciben tu IP al cargarlas.</li>
        </ul>
        <p>Estos servicios se rigen por sus propias políticas de privacidad y cookies.</p>
      </Section>

      <Section title="5. Cómo borrarlas">
        <p>Puedes borrar las cookies y los datos de Spotly desde la configuración de tu navegador. Si lo haces, se cerrará tu sesión y deberás volver a ingresar. Dudas<Contact />.</p>
      </Section>
    </>
  );
}
