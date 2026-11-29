import React, { Suspense, useEffect, useState } from 'react';
import { lazyWithRetry, preload } from './lib/lazyWithRetry.ts';
import { AppErrorBoundary } from './components/AppErrorBoundary.tsx';
import { BrandLogo } from './components/BrandLogo.tsx';
import { AppProvider, useApp } from './context/AppContext.tsx';
import { Header } from './components/Header.tsx';
import { HomePage } from './pages/HomePage.tsx';
import { Space } from './types.ts';
import { Routes, Route, Link, Navigate, useNavigate, useLocation, useNavigationType } from 'react-router-dom';
import { authReturnPath, isAuthPath } from './utils/authRedirect.ts';
import { AnimatePresence, MotionConfig } from 'motion/react';
import { PageTransition, ScrollProgress } from './components/motion/Motion.tsx';
import { CookieBanner } from './components/CookieBanner.tsx';

// Las páginas se cargan bajo demanda para que la portada descargue solo lo que necesita.
const SpaceDetailPage = lazyWithRetry(() => import('./pages/SpaceDetailPage.tsx').then((m) => ({ default: m.SpaceDetailPage })));
const LoginPage = lazyWithRetry(() => import('./pages/LoginPage.tsx').then((m) => ({ default: m.LoginPage })));
const RegisterPage = lazyWithRetry(() => import('./pages/RegisterPage.tsx').then((m) => ({ default: m.RegisterPage })));
const VerifyEmailPage = lazyWithRetry(() => import('./pages/VerifyEmailPage.tsx').then((m) => ({ default: m.VerifyEmailPage })));
const ResetPasswordPage = lazyWithRetry(() => import('./pages/ResetPasswordPage.tsx').then((m) => ({ default: m.ResetPasswordPage })));
const ForgotPasswordPage = lazyWithRetry(() => import('./pages/ForgotPasswordPage.tsx').then((m) => ({ default: m.ForgotPasswordPage })));
const OwnerDashboardPage = lazyWithRetry(() => import('./pages/OwnerDashboardPage.tsx').then((m) => ({ default: m.OwnerDashboardPage })));
const AdminDashboardPage = lazyWithRetry(() => import('./pages/AdminDashboardPage.tsx').then((m) => ({ default: m.AdminDashboardPage })));
const TenantReservationsPage = lazyWithRetry(() => import('./pages/TenantReservationsPage.tsx').then((m) => ({ default: m.TenantReservationsPage })));
const OnboardingPage = lazyWithRetry(() => import('./pages/OnboardingPage.tsx').then((m) => ({ default: m.OnboardingPage })));
const ProfilePage = lazyWithRetry(() => import('./pages/ProfilePage.tsx').then((m) => ({ default: m.ProfilePage })));
const FavoritesPage = lazyWithRetry(() => import('./pages/FavoritesPage.tsx').then((m) => ({ default: m.FavoritesPage })));
const SupportPage = lazyWithRetry(() => import('./pages/SupportPage.tsx').then((m) => ({ default: m.SupportPage })));
const NotFoundPage = lazyWithRetry(() => import('./pages/NotFoundPage.tsx').then((m) => ({ default: m.NotFoundPage })));
const LegalPage = lazyWithRetry(() => import('./pages/LegalPage.tsx').then((m) => ({ default: m.LegalPage })));
const OwnerUpgradeModal = lazyWithRetry(() => import('./components/OwnerUpgradeModal.tsx').then((m) => ({ default: m.OwnerUpgradeModal })));
const WalletPage = lazyWithRetry(() => import('./pages/WalletPage.tsx').then((m) => ({ default: m.WalletPage })));
const SiteMapPage = lazyWithRetry(() => import('./pages/SiteMapPage.tsx').then((m) => ({ default: m.SiteMapPage })));

// Páginas que dependen de la sesión: mientras se comprueba si hay sesión activa
// se muestra un aviso de carga en vez de la pantalla "Inicia sesión".
const PROTECTED_PREFIXES = ['/my-bookings', '/owner', '/admin', '/onboarding', '/profile', '/favorites', '/support', '/billetera'];
const isProtectedPath = (path: string) => PROTECTED_PREFIXES.some((p) => path === p || path.startsWith(`${p}/`));

/** Carga de una página: logo que late y un texto, sin saltos de diseño. */
function PageLoading({ label = 'Cargando…' }: { label?: string }) {
  return (
    <div className="flex min-h-[70vh] flex-col items-center justify-center gap-4" role="status" aria-live="polite">
      <span className="relative flex h-12 w-12 items-center justify-center">
        <span className="absolute inset-0 rounded-full bg-rose-500/15 motion-safe:animate-ping" />
        <span className="h-4 w-4 rounded-full bg-rose-600" />
      </span>
      <span className="text-sm text-slate-600">{label}</span>
    </div>
  );
}

function AppContent() {
  const { currentUser, spaces, authReady, logout, logoutPending } = useApp();
  const navigate = useNavigate();
  const location = useLocation();
  const navigationType = useNavigationType();
  const [selectedSpace, setSelectedSpace] = useState<Space | null>(null);
  const [isOwnerUpgradeModalOpen, setIsOwnerUpgradeModalOpen] = useState(false);
  
  // Página a la que se vuelve después de iniciar sesión o registrarse.
  const currentPath = `${location.pathname}${location.search}`;
  const returnTarget = isAuthPath(location.pathname)
    ? authReturnPath(location.state)
    : currentPath;

  const handleOpenAuth = (mode: 'login' | 'register', notice?: string) => {
    // Entre login y registro se reemplaza la entrada para que "atrás" no rebote entre ambas.
    navigate(mode === 'login' ? '/login' : '/register', {
      state: { notice, from: returnTarget },
      replace: isAuthPath(location.pathname),
    });
  };

  const handleOpenOwnerUpgrade = () => {
    if (!currentUser) {
      handleOpenAuth('login', 'Inicia sesión para acceder a las funciones de propietario.');
      return;
    }
    if (currentUser.role === 'owner' || currentUser.ownerTermsAccepted) {
      // "Publicar" lleva directo al formulario de publicación del panel.
      navigate('/owner', { state: { openPublish: true } });
      return;
    }
    setIsOwnerUpgradeModalOpen(true);
  };

  // Cierre de sesión pedido desde una página privada: normalmente lo ejecuta
  // onExitComplete al terminar la transición; si no hay transición (ya estaba en la
  // portada), se cierra igual a los 2,5 s.
  useEffect(() => {
    if (!logoutPending) return;
    const t = window.setTimeout(() => void logout(), 2500);
    return () => window.clearTimeout(t);
  }, [logoutPending]);

  // Título de la pestaña según la página: con varias pestañas abiertas se distinguen, y
  // el historial y los lectores de pantalla dicen dónde se está.
  useEffect(() => {
    const path = location.pathname;
    const spaceId = path.startsWith('/space/') ? decodeURIComponent(path.slice(7)) : null;
    const spaceTitle = spaceId ? spaces.find((x) => x.id === spaceId)?.title : null;
    const TITLES: Record<string, string> = {
      '/login': 'Iniciar sesión',
      '/register': 'Crear cuenta',
      '/forgot-password': 'Recuperar contraseña',
      '/verificar-correo': 'Verificar correo',
      '/restablecer-contrasena': 'Nueva contraseña',
      '/favorites': 'Favoritos',
      '/my-bookings': 'Mis reservas',
      '/owner': 'Mis espacios',
      '/admin': 'Administración',
      '/onboarding': 'Verificar identidad',
      '/profile': 'Mi perfil',
      '/support': 'Ayuda y soporte',
      '/billetera': 'Billetera',
      '/aviso-legal': 'Aviso legal',
      '/mapa-del-sitio': 'Mapa del sitio',
      '/terminos': 'Términos y condiciones',
      '/privacidad': 'Política de privacidad',
      '/cookies': 'Política de cookies',
    };
    const known = path === '/' || path.startsWith('/space/') || path in TITLES;
    const page = path === '/' ? null : spaceTitle || (path.startsWith('/space/') ? 'Espacio' : TITLES[path] || (known ? null : 'Página no encontrada'));
    // /admin para quien no es admin es «Página no encontrada»: el título tampoco lo delata.
    const shown = path === '/admin' && currentUser?.role !== 'admin' ? 'Página no encontrada' : page;
    document.title = shown ? `${shown} · Spotly` : 'Spotly · Arriendo de espacios en Chile';
  }, [location.pathname, spaces, currentUser?.role]);

  const handleNavigate = (view: string, options?: { replace?: boolean }) => {
    if (view === 'login' || view === 'register') {
      handleOpenAuth(view);
      window.scrollTo({ top: 0, behavior: 'smooth' });
      return;
    }
    if (view === 'owner' && currentUser && currentUser.role === 'tenant' && !currentUser.ownerTermsAccepted) {
      setIsOwnerUpgradeModalOpen(true);
      return;
    }
    
    // Map view string to route
    const routes: Record<string, string> = {
      'home': '/',
      'space-detail': '/space',
      'favorites': '/favorites',
      'login': '/login',
      'register': '/register',
      'forgot-password': '/forgot-password',
      'my-bookings': '/my-bookings',
      'tenant-reservations': '/my-bookings',
      'owner': '/owner',
      'admin': '/admin',
      'onboarding': '/onboarding',
      'profile': '/profile',
      'support': '/support',
      'terms': '/terminos',
      'privacy': '/privacidad',
      'cookies': '/cookies',
      'legal-notice': '/aviso-legal',
      'sitemap': '/mapa-del-sitio',
      'wallet': '/billetera'
    };
    
    navigate(routes[view] || '/', {
      // Desde login o registro se reemplaza para que "atrás" no vuelva al formulario.
      replace: options?.replace || isAuthPath(location.pathname),
      state: view === 'forgot-password' ? { from: returnTarget } : undefined,
    });
    window.scrollTo({ top: 0, behavior: 'smooth' });
  };

  const handleSelectSpace = (space: Space) => {
    setSelectedSpace(space);
    navigate(`/space/${space.id}`);
    window.scrollTo({ top: 0, behavior: 'smooth' });
  };

  // Extract current view string from location for Header compatibility
  const currentViewString = location.pathname === '/' ? 'home' 
    : location.pathname.startsWith('/space') ? 'space-detail'
    : location.pathname.slice(1);
  const canAccessOwnerDashboard = currentUser?.role === 'admin'
    || currentUser?.role === 'owner'
    || Boolean(currentUser?.ownerTermsAccepted);
  // Precarga el panel que esta persona usa, para que abra al instante.
  useEffect(() => {
    if (!currentUser) return;
    if (currentUser.role === 'admin') preload(() => import('./pages/AdminDashboardPage.tsx'));
    else if (canAccessOwnerDashboard) preload(() => import('./pages/OwnerDashboardPage.tsx'));
    preload(() => import('./pages/SpaceDetailPage.tsx'));
  }, [currentUser?.id, currentUser?.role, canAccessOwnerDashboard]);

  // Los paneles de propietario y administración traen su propio menú (sin encabezado ni pie).
  const isDashboardRoute = Boolean(currentUser) && authReady && (
    (location.pathname === '/owner' && canAccessOwnerDashboard) ||
    (location.pathname === '/admin' && currentUser?.role === 'admin')
  );

  return (
    <div className="min-h-screen bg-stone-50 text-slate-800 flex flex-col font-sans antialiased selection:bg-rose-500 selection:text-white">
      <ScrollProgress />
      {/* Header Principal */}
      {!isDashboardRoute && <Header
        currentView={currentViewString as any}
        onNavigate={handleNavigate}
        onOpenOwnerUpgrade={handleOpenOwnerUpgrade}
        onOpenAuth={handleOpenAuth}
      />}

      {/* Contenido Principal */}
      <main
        className={
          isDashboardRoute
            ? 'flex-1 w-full min-w-0 overflow-x-clip'
            : 'flex-1 max-w-7xl 2xl:max-w-[1536px] w-full mx-auto px-3 sm:px-5 lg:px-8 pt-3 sm:pt-5 pb-8 sm:pb-10 min-w-0 overflow-x-clip'
        }
      >
        <AppErrorBoundary resetKey={location.pathname}>
        <Suspense fallback={<PageLoading />}>
        <AnimatePresence
          mode="wait"
          initial={false}
          onExitComplete={() => {
            // La página nueva siempre parte arriba (con "atrás" el navegador recupera la
            // posición). Se hace aquí, entre la salida de una página y la entrada de la
            // otra: si se hace antes, la página que sale puede dejar el scroll abajo.
            if (navigationType !== 'POP' && !location.hash) window.scrollTo({ top: 0, left: 0, behavior: 'instant' as ScrollBehavior });
            if (logoutPending) void logout();
          }}
        >
        <PageTransition key={location.pathname}>
        {!authReady && isProtectedPath(location.pathname) ? (
          <PageLoading label="Cargando tu sesión…" />
        ) : (
        <Routes location={location}>
          <Route path="/" element={
            <HomePage
              onOpenOwnerUpgrade={handleOpenOwnerUpgrade}
              onNavigate={handleNavigate}
              onOpenAuth={handleOpenAuth}
              onSelectSpace={handleSelectSpace}
            />
          } />
          
          <Route path="/space/:id" element={
            <SpaceDetailPage
              space={selectedSpace || spaces[0]}
              onNavigate={handleNavigate}
              onOpenAuth={handleOpenAuth}
            />
          } />
          
          {/* /space sin id no es una página: se va al catálogo (antes mostraba un espacio cualquiera). */}
          <Route path="/space" element={<Navigate to="/" replace />} />

          <Route path="/login" element={<LoginPage onNavigate={handleNavigate} />} />
          <Route path="/register" element={<RegisterPage onNavigate={handleNavigate} />} />
          <Route path="/forgot-password" element={<ForgotPasswordPage onNavigate={handleNavigate} />} />
          <Route path="/verificar-correo" element={<VerifyEmailPage />} />
          <Route path="/restablecer-contrasena" element={<ResetPasswordPage />} />

          <Route path="/favorites" element={
            <FavoritesPage
              onNavigate={handleNavigate}
              onSelectSpace={handleSelectSpace}
            />
          } />

          <Route path="/my-bookings" element={
            <TenantReservationsPage
              onNavigate={handleNavigate}
              onOpenOwnerUpgrade={handleOpenOwnerUpgrade}
              onOpenAuth={handleOpenAuth}
            />
          } />

          <Route path="/owner" element={canAccessOwnerDashboard ? (
              <OwnerDashboardPage
                onOpenOwnerUpgrade={handleOpenOwnerUpgrade}
                onNavigate={handleNavigate}
                onOpenAuth={handleOpenAuth}
              />
            ) : (
              <NotFoundPage onNavigate={handleNavigate} showLogin={!currentUser} restricted />
            )} />

          {/* Para quien no es admin, /admin es una página que no existe: no se revela el panel. */}
          <Route path="/admin" element={currentUser?.role === 'admin'
            ? <AdminDashboardPage onOpenAuth={handleOpenAuth} onNavigate={handleNavigate} />
            : <NotFoundPage onNavigate={handleNavigate} showLogin={!currentUser} />
          } />

          <Route path="/onboarding" element={
            <OnboardingPage
              onNavigate={handleNavigate}
              onOpenAuth={handleOpenAuth}
            />
          } />

          <Route path="/profile" element={
            <ProfilePage
              onNavigate={handleNavigate}
              onOpenOwnerUpgrade={handleOpenOwnerUpgrade}
              onOpenAuth={handleOpenAuth}
            />
          } />

          <Route path="/support" element={
            <SupportPage
              onNavigate={handleNavigate}
              onOpenAuth={handleOpenAuth}
            />
          } />

          <Route path="/billetera" element={<WalletPage onOpenAuth={handleOpenAuth} />} />
          <Route path="/aviso-legal" element={<LegalPage document="notice" />} />
          <Route path="/mapa-del-sitio" element={<SiteMapPage />} />
          <Route path="/terminos" element={<LegalPage document="terms" />} />
          <Route path="/privacidad" element={<LegalPage document="privacy" />} />
          <Route path="/cookies" element={<LegalPage document="cookies" />} />

          <Route path="*" element={<NotFoundPage onNavigate={handleNavigate} showLogin={!currentUser} />} />
        </Routes>
        )}
        </PageTransition>
        </AnimatePresence>
        </Suspense>
        </AppErrorBoundary>
      </main>

      {/* Modal de Conversión de Arrendatario a Propietario (Aceptación de Términos) */}
      <Suspense fallback={null}>
        {isOwnerUpgradeModalOpen && (
          <OwnerUpgradeModal
            isOpen={isOwnerUpgradeModalOpen}
            onClose={() => setIsOwnerUpgradeModalOpen(false)}
            onSuccessNavigate={() => {
              navigate('/owner', { state: { openPublish: true } });
            }}
          />
        )}
      </Suspense>

      {/* Footer Institucional Chileno (los paneles usan su propio menú) */}
      {!isDashboardRoute && (
      <footer className="bg-slate-900 text-slate-500 text-sm mt-16 border-t border-slate-800">
        <div className="max-w-7xl 2xl:max-w-[1536px] mx-auto px-4 sm:px-6 lg:px-8 py-10 space-y-8">
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-5 gap-8">
            <div className="space-y-3">
              <BrandLogo tone="light" className="text-[1.6rem]" />
              <p className="text-slate-500 leading-relaxed text-sm">
                Una plataforma para encontrar y publicar espacios con modalidades de arriendo flexibles. Revisa los detalles y condiciones de cada publicación.
              </p>
            </div>

            <div>
              <h2 className="text-white text-sm font-semibold mb-3">Encuentra un espacio</h2>
              <p className="text-sm leading-relaxed mb-3">Explora las publicaciones disponibles y revisa sus precios, ubicación y condiciones.</p>
              <button type="button" onClick={() => handleNavigate('home')} className="text-rose-300 hover:text-white font-semibold transition">
                Ir al catálogo
              </button>
            </div>

            <div>
              <h2 className="text-white text-sm font-semibold mb-3">Publica tu espacio</h2>
              <p className="text-sm leading-relaxed mb-3">Administra tus publicaciones y solicitudes desde el panel de propietario.</p>
              <button type="button" onClick={handleOpenOwnerUpgrade} className="text-rose-300 hover:text-white font-semibold transition">
                Comenzar a publicar
              </button>
            </div>

            <div>
              <h2 className="text-white text-sm font-semibold mb-3">¿Necesitas ayuda?</h2>
              <p className="text-sm leading-relaxed mb-3">Encuentra orientación para tu cuenta, publicaciones y reservas.</p>
              <button type="button" onClick={() => handleNavigate('support')} className="text-rose-300 hover:text-white font-semibold transition">
                Ir a ayuda y soporte
              </button>
            </div>

            <div>
              <h2 className="text-white text-sm font-semibold mb-3">Información legal</h2>
              <ul className="space-y-1 text-sm">
                {[
                  ['/aviso-legal', 'Aviso legal'],
                  ['/terminos', 'Términos y condiciones'],
                  ['/privacidad', 'Política de privacidad'],
                  ['/cookies', 'Política de cookies'],
                  ['/mapa-del-sitio', 'Mapa del sitio'],
                ].map(([href, label]) => (
                  <li key={href}>
                    <Link to={href} onClick={() => window.scrollTo({ top: 0 })} className="inline-block py-1.5 text-slate-300 hover:text-white transition">
                      {label}
                    </Link>
                  </li>
                ))}
              </ul>
            </div>
          </div>

          <div className="pt-6 border-t border-slate-800 flex flex-col sm:flex-row items-center justify-between gap-3 text-sm text-slate-400">
            <span>© {new Date().getFullYear()} Spotly.</span>
            <span>La disponibilidad y las condiciones dependen de cada publicación.</span>
          </div>
        </div>
      </footer>
      )}

      <CookieBanner />
    </div>
  );
}

export function App() {
  return (
    // Los efectos se muestran también con "movimiento reducido" activo en el sistema
    // (ver src/lib/motionPreference.ts).
    <MotionConfig reducedMotion="never">
      <AppProvider>
        <AppContent />
      </AppProvider>
    </MotionConfig>
  );
}
export default App;
