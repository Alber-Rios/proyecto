import React, { Suspense, useState, useMemo, useEffect, useRef } from 'react';
import { lazyWithRetry } from '../lib/lazyWithRetry.ts';
import { Space, DigitalContract, RentalModality } from '../types.ts';
import { getSpaceAvailableModalities } from '../utils/formatters.ts';
import { useApp } from '../context/AppContext.tsx';
import { SpaceCard } from '../components/SpaceCard.tsx';
import { SpaceFilters, ALL_LOCATIONS, spaceRegion } from '../components/SpaceFilters.tsx';
const BookingModal = lazyWithRetry(() => import('../components/BookingModal.tsx').then((m) => ({ default: m.BookingModal })));
const ContractModal = lazyWithRetry(() => import('../components/ContractModal.tsx').then((m) => ({ default: m.ContractModal })));

import { motion, AnimatePresence } from 'motion/react';
import { HeroBackdrop } from '../components/HeroBackdrop.tsx';
import { AnimatedNumber } from '../components/motion/AnimatedNumber.tsx';
import { useReducedMotion } from '../lib/motionPreference.ts';
import { Reveal, Stagger, staggerChild, SplitWords, Spotlight, Magnetic, EASE_LUXE } from '../components/motion/Motion.tsx';
import {
  Building,
  ArrowRight,
  Compass,
  Search,
  CalendarCheck2,
  ListPlus,
  ChevronDown,
} from 'lucide-react';

/** Espacios que se muestran de una vez; el resto aparece con "Ver más". */
const PAGE_SIZE = 9;

const RATE_TO_MODALITY: Record<'hour' | 'day' | 'month', RentalModality> = {
  hour: 'por_hora',
  day: 'por_dia',
  month: 'mensual',
};

interface HomePageProps {
  onOpenOwnerUpgrade: () => void;
  onNavigate: (view: string) => void;
  onOpenAuth?: (mode: 'login' | 'register', notice?: string) => void;
  onSelectSpace?: (space: Space) => void;
}

export const HomePage: React.FC<HomePageProps> = ({
  onOpenOwnerUpgrade,
  onNavigate,
  onOpenAuth,
  onSelectSpace,
}) => {
  const { spaces, currentUser } = useApp();
  const reduceMotion = useReducedMotion();

  const [searchTerm, setSearchTerm] = useState('');
  const [selectedCategory, setSelectedCategory] = useState('all');
  const [selectedEnvironment, setSelectedEnvironment] = useState<'all' | 'abierto' | 'cerrado'>('all');
  const [selectedRateModality, setSelectedRateModality] = useState<'all' | 'hour' | 'day' | 'month'>('all');
  const [selectedRegion, setSelectedRegion] = useState(ALL_LOCATIONS);
  const [selectedCommune, setSelectedCommune] = useState(ALL_LOCATIONS);
  const [minSurfaceM2, setMinSurfaceM2] = useState(10);

  const [selectedSpace, setSelectedSpace] = useState<Space | null>(null);
  const [isBookingOpen, setIsBookingOpen] = useState(false);
  const [createdContract, setCreatedContract] = useState<DigitalContract | null>(null);
  const [isContractOpen, setIsContractOpen] = useState(false);

  const activeSpaces = useMemo(() => spaces.filter((space) => space.status === 'active'), [spaces]);

  // ¿Cumple el espacio los filtros? `ignoreCategory` permite contar cuántos hay por categoría.
  const matchesFilters = (space: Space, ignoreCategory = false) => {
    if (searchTerm) {
      const term = searchTerm.toLowerCase();
      const matchesTitle = space.title.toLowerCase().includes(term);
      const matchesAddress = space.address.toLowerCase().includes(term);
      const matchesCommune = space.commune.toLowerCase().includes(term);
      const matchesAmenities = space.amenities.some((a) => a.toLowerCase().includes(term));
      if (!matchesTitle && !matchesAddress && !matchesCommune && !matchesAmenities) return false;
    }
    if (!ignoreCategory && selectedCategory !== 'all' && space.category !== selectedCategory) return false;
    if (selectedEnvironment !== 'all' && space.spaceEnvironment !== selectedEnvironment) return false;
    if (selectedRegion !== ALL_LOCATIONS && spaceRegion(space) !== selectedRegion) return false;
    if (selectedCommune !== ALL_LOCATIONS && space.commune !== selectedCommune) return false;
    // Un espacio puede arrendarse en varias modalidades: basta con que tenga habilitada la elegida.
    if (selectedRateModality !== 'all' && !getSpaceAvailableModalities(space).includes(RATE_TO_MODALITY[selectedRateModality])) return false;
    if (space.surfaceM2 < minSurfaceM2) return false;
    return true;
  };

  const filterDeps = [activeSpaces, searchTerm, selectedCategory, selectedEnvironment, selectedRateModality, selectedRegion, selectedCommune, minSurfaceM2];

  const filteredSpaces = useMemo(
    () => activeSpaces.filter((space) => matchesFilters(space)),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    filterDeps
  );

  // Cuántos espacios hay de cada categoría con el resto de los filtros aplicados.
  const categoryCounts = useMemo(() => {
    const counts: Record<string, number> = {};
    activeSpaces.forEach((space) => {
      if (matchesFilters(space, true)) counts[space.category] = (counts[space.category] ?? 0) + 1;
    });
    return counts;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, filterDeps);

  // Si la categoría elegida se queda sin espacios por otro filtro, se vuelve a "Todos".
  useEffect(() => {
    if (selectedCategory !== 'all' && !categoryCounts[selectedCategory]) setSelectedCategory('all');
  }, [categoryCounts, selectedCategory]);

  // "Ver más": se muestran PAGE_SIZE espacios y se agregan más al pedirlo.
  const [visibleCount, setVisibleCount] = useState(PAGE_SIZE);
  useEffect(() => {
    setVisibleCount(PAGE_SIZE);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, filterDeps);
  const visibleSpaces = filteredSpaces.slice(0, visibleCount);
  const remaining = filteredSpaces.length - visibleSpaces.length;

  // Aviso flotante "Ver más" mientras el usuario baja por la lista y aún quedan espacios.
  const gridEndRef = useRef<HTMLDivElement>(null);
  const listingsRef = useRef<HTMLDivElement>(null);
  const [showFloatingMore, setShowFloatingMore] = useState(false);
  useEffect(() => {
    const end = gridEndRef.current;
    const list = listingsRef.current;
    if (!end || !list || remaining <= 0) {
      setShowFloatingMore(false);
      return;
    }
    let listVisible = false;
    let endVisible = false;
    const update = () => setShowFloatingMore(listVisible && !endVisible);
    const listObserver = new IntersectionObserver(([entry]) => {
      listVisible = entry.isIntersecting;
      update();
    });
    const endObserver = new IntersectionObserver(([entry]) => {
      endVisible = entry.isIntersecting;
      update();
    });
    listObserver.observe(list);
    endObserver.observe(end);
    return () => {
      listObserver.disconnect();
      endObserver.disconnect();
    };
  }, [remaining]);

  const showMore = () => setVisibleCount((n) => n + PAGE_SIZE);
  const scrollToMore = () => gridEndRef.current?.scrollIntoView({ behavior: 'smooth', block: 'center' });

  const handleSelectSpace = (space: Space) => {
    setSelectedSpace(space);
    if (onSelectSpace) {
      onSelectSpace(space);
    } else {
      setIsBookingOpen(true);
    }
  };

  const handleBookingSuccess = (contract: DigitalContract) => {
    setCreatedContract(contract);
    setIsContractOpen(true);
  };

  const handleResetFilters = () => {
    setSearchTerm('');
    setSelectedCategory('all');
    setSelectedEnvironment('all');
    setSelectedRateModality('all');
    setSelectedRegion(ALL_LOCATIONS);
    setSelectedCommune(ALL_LOCATIONS);
    setMinSurfaceM2(10);
  };

  const handlePublishSpace = () => {
    if (!currentUser) {
      onOpenAuth?.('register', 'Crea tu cuenta para publicar y administrar un espacio.');
    } else {
      // Propietarios: abre el formulario de publicación; arrendatarios: alta como propietario.
      onOpenOwnerUpgrade();
    }
  };

  const scrollToListings = () => {
    document.getElementById('espacios')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  };

  return (
    <div className="space-y-10 pb-16">
      {/* Hero Section */}
      <Spotlight className="isolate overflow-hidden rounded-[2rem] bg-stone-950 text-white shadow-[0_40px_80px_-30px_rgba(12,10,9,0.6)]">
        <section className="relative rounded-[2rem] min-h-[30rem] sm:min-h-[34rem] flex items-center px-6 py-14 sm:px-14 sm:py-20">
          {/* Fondo: fotos de espacios que se pueden arrendar */}
          <HeroBackdrop />

          <div className="relative z-10 max-w-3xl space-y-7">
            <h1 className="font-display text-[2.6rem] sm:text-7xl leading-[1.02] tracking-tight">
              <SplitWords text="Un lugar para trabajar, crear o reunirte." />{' '}
              <motion.em
                className="inline-block text-rose-300"
                initial={{ opacity: 0, y: 20 }}
                animate={{ opacity: 1, y: 0 }}
                transition={{ duration: 1, ease: EASE_LUXE, delay: 0.55 }}
              >
                Por hora, día o mes.
              </motion.em>
            </h1>
            <motion.p
              initial={{ opacity: 0, y: 14 }}
              animate={{ opacity: 1, y: 0 }}
              transition={{ duration: 0.9, ease: EASE_LUXE, delay: 0.7 }}
              className="text-stone-300 text-base sm:text-lg leading-relaxed max-w-xl"
            >
              Explora espacios disponibles y revisa sus precios, ubicación, equipamiento y modalidades antes de solicitar una reserva.
            </motion.p>
            <motion.div
              initial={{ opacity: 0, y: 14 }}
              animate={{ opacity: 1, y: 0 }}
              transition={{ duration: 0.9, ease: EASE_LUXE, delay: 0.85 }}
              className="flex flex-col sm:flex-row gap-3 pt-1"
            >
              <Magnetic>
                <button
                  type="button"
                  onClick={scrollToListings}
                  className="shine group inline-flex w-full sm:w-auto items-center justify-center gap-2 rounded-full bg-white px-6 py-3.5 text-sm font-semibold text-stone-950 shadow-[0_10px_30px_-10px_rgba(255,255,255,0.5)] transition-transform duration-300 hover:scale-[1.03] active:scale-[0.98] cursor-pointer"
                >
                  <Search className="h-4 w-4" /> Buscar espacios
                  <ArrowRight className="h-4 w-4 transition-transform duration-300 group-hover:translate-x-1" />
                </button>
              </Magnetic>
              <Magnetic>
                <button
                  type="button"
                  onClick={handlePublishSpace}
                  className="inline-flex w-full sm:w-auto items-center justify-center gap-2 rounded-full border border-white/20 bg-white/5 px-6 py-3.5 text-sm font-semibold text-white backdrop-blur-md transition duration-300 hover:bg-white/15 hover:border-white/40 cursor-pointer"
                >
                  <Building className="h-4 w-4" /> Publicar un espacio
                </button>
              </Magnetic>
            </motion.div>
            {activeSpaces.length > 0 && (
              <motion.dl
                initial={{ opacity: 0 }}
                animate={{ opacity: 1 }}
                transition={{ duration: 1, delay: 1.1 }}
                className="flex gap-10 pt-5 border-t border-white/10"
              >
                <div>
                  <dt className="text-xs tracking-[0.2em] text-stone-400">Espacios</dt>
                  <dd className="font-display text-3xl"><AnimatedNumber text={String(activeSpaces.length)} duration={1600} /></dd>
                </div>
                <div>
                  <dt className="text-xs tracking-[0.2em] text-stone-400">Comunas</dt>
                  <dd className="font-display text-3xl"><AnimatedNumber text={String(new Set(activeSpaces.map((sp) => sp.commune)).size)} duration={1600} /></dd>
                </div>
              </motion.dl>
            )}
          </div>
        </section>
      </Spotlight>

      {/* Barra de Filtros */}
      <section id="espacios" className="scroll-mt-24 space-y-4">
        <Reveal className="flex flex-col gap-1 sm:flex-row sm:items-end sm:justify-between">
          <h2 className="font-display text-3xl tracking-tight text-slate-900">Espacios disponibles</h2>
          <p className="text-sm text-slate-500">Filtra por ubicación, tipo y modalidad de arriendo.</p>
        </Reveal>
        <SpaceFilters
          searchTerm={searchTerm}
          onSearchChange={setSearchTerm}
          selectedCategory={selectedCategory}
          onCategoryChange={setSelectedCategory}
          selectedEnvironment={selectedEnvironment}
          onEnvironmentChange={setSelectedEnvironment}
          selectedRateModality={selectedRateModality}
          onRateModalityChange={setSelectedRateModality}
          selectedRegion={selectedRegion}
          onRegionChange={setSelectedRegion}
          selectedCommune={selectedCommune}
          onCommuneChange={setSelectedCommune}
          availableSpaces={activeSpaces}
          categoryCounts={categoryCounts}
          minSurfaceM2={minSurfaceM2}
          onMinSurfaceChange={setMinSurfaceM2}
          onReset={handleResetFilters}
        />
      </section>

      {/* Conteo de Resultados */}
      <div className="flex items-center justify-between px-1">
        <p className="text-xs font-semibold text-slate-500">
          <span className="text-slate-900 font-bold">{filteredSpaces.length}</span> {filteredSpaces.length === 1 ? 'resultado' : 'resultados'}
          {remaining > 0 && <span className="text-slate-400"> · mostrando {visibleSpaces.length}</span>}
        </p>
      </div>

      {/* Grid de Espacios */}
      {activeSpaces.length === 0 ? (
        <div className="bg-white rounded-3xl border border-slate-200 p-10 sm:p-14 text-center space-y-3 shadow-2xs">
          <div className="w-12 h-12 rounded-2xl bg-rose-50 text-rose-600 mx-auto flex items-center justify-center">
            <Building className="w-6 h-6" />
          </div>
          <h3 className="text-base sm:text-lg font-bold text-slate-900">
            Aún no hay espacios publicados en el catálogo
          </h3>
          <p className="text-xs sm:text-sm text-slate-500 max-w-md mx-auto leading-relaxed">
            Cuando haya espacios publicados y disponibles, aparecerán aquí con sus características y condiciones.
          </p>
          <div className="pt-2">
            <button
              onClick={handlePublishSpace}
              className="px-5 py-2.5 bg-rose-600 hover:bg-rose-700 text-white text-xs font-bold rounded-xl transition cursor-pointer inline-flex items-center gap-2 shadow-xs"
            >
              <span>Publicar un espacio</span>
              <ArrowRight className="w-3.5 h-3.5" />
            </button>
          </div>
        </div>
      ) : filteredSpaces.length === 0 ? (
        <div className="bg-white rounded-3xl border border-slate-200 p-12 text-center space-y-3">
          <div className="w-12 h-12 rounded-full bg-slate-100 mx-auto flex items-center justify-center text-slate-500">
            <Compass className="w-6 h-6" />
          </div>
          <h3 className="text-base font-bold text-slate-800">No encontramos espacios con esos filtros</h3>
          <p className="text-xs text-slate-500 max-w-sm mx-auto">
            Prueba con otra región o comuna, otra modalidad o una superficie menor, o limpia la búsqueda.
          </p>
          <button
            onClick={handleResetFilters}
            className="mt-2 px-4 py-2 bg-slate-900 text-white text-xs font-semibold rounded-xl hover:bg-slate-800 transition"
          >
            Limpiar filtros
          </button>
        </div>
      ) : (
        <div ref={listingsRef} className="space-y-8">
          {/* Al filtrar, las tarjetas deben aparecer al tiro: entrada corta (máx. ~0,3 s),
              sin esperar a que la grilla "entre en pantalla" ni a que salgan las anteriores. */}
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-6">
            <AnimatePresence mode="popLayout" initial={false}>
              {visibleSpaces.map((space, i) => (
                <motion.div
                  key={space.id}
                  layout={reduceMotion ? false : 'position'}
                  initial={reduceMotion ? false : { opacity: 0, y: 8 }}
                  animate={{ opacity: 1, y: 0 }}
                  exit={reduceMotion ? undefined : { opacity: 0, transition: { duration: 0.12 } }}
                  transition={{
                    duration: 0.22,
                    ease: EASE_LUXE,
                    delay: Math.min(i % PAGE_SIZE, 5) * 0.03,
                    layout: { duration: 0.25, ease: EASE_LUXE },
                  }}
                >
                  <SpaceCard space={space} onSelect={handleSelectSpace} />
                </motion.div>
              ))}
            </AnimatePresence>
          </div>

          <div ref={gridEndRef} className="flex flex-col items-center gap-2">
            {remaining > 0 ? (
              <>
                <p className="text-xs text-slate-500">
                  Viendo {visibleSpaces.length} de {filteredSpaces.length} espacios
                </p>
                <div className="h-1 w-40 rounded-full bg-slate-200 overflow-hidden">
                  <div
                    className="h-full bg-rose-500 transition-[width] duration-500"
                    style={{ width: `${(visibleSpaces.length / filteredSpaces.length) * 100}%` }}
                  />
                </div>
                <button
                  type="button"
                  onClick={showMore}
                  className="mt-2 inline-flex items-center gap-2 rounded-full border border-slate-300 bg-white px-6 py-3 text-sm font-bold text-slate-900 shadow-xs transition hover:border-slate-900 hover:shadow-md active:scale-[0.98] cursor-pointer"
                >
                  Ver {Math.min(PAGE_SIZE, remaining)} más{remaining > PAGE_SIZE ? ` (quedan ${remaining})` : ''}
                  <ChevronDown className="h-4 w-4" />
                </button>
              </>
            ) : filteredSpaces.length > PAGE_SIZE ? (
              <p className="text-xs text-slate-500">Ya viste los {filteredSpaces.length} espacios.</p>
            ) : null}
          </div>
        </div>
      )}

      <AnimatePresence>
        {showFloatingMore && (
          <motion.button
            type="button"
            onClick={scrollToMore}
            initial={{ opacity: 0, y: 16 }}
            animate={{ opacity: 1, y: 0 }}
            exit={{ opacity: 0, y: 16 }}
            transition={{ duration: 0.25, ease: EASE_LUXE }}
            className="fixed bottom-6 left-1/2 -translate-x-1/2 z-40 inline-flex items-center gap-2 rounded-full bg-slate-900 px-5 py-3 text-sm font-semibold text-white shadow-[0_12px_30px_-10px_rgba(15,23,42,0.6)] hover:bg-slate-800 cursor-pointer"
          >
            Ver más · {remaining} {remaining === 1 ? 'espacio' : 'espacios'}
            <ChevronDown className="h-4 w-4" />
          </motion.button>
        )}
      </AnimatePresence>

      <section id="como-funciona" className="scroll-mt-24 space-y-5 pt-4">
        <Reveal className="max-w-2xl space-y-2">
          <h2 className="font-display text-3xl sm:text-4xl tracking-tight text-slate-900">¿Cómo funciona Spotly?</h2>
          <p className="text-sm leading-relaxed text-slate-600">Elige si vienes a encontrar un espacio o a publicar uno. Cada paso queda visible desde tu cuenta.</p>
        </Reveal>
        <Stagger className="grid gap-4 md:grid-cols-2">
          <motion.article variants={staggerChild} whileHover={{ y: -6 }} className="rounded-3xl border border-stone-200 bg-white p-7 shadow-sm transition-shadow duration-500 hover:shadow-[0_30px_60px_-25px_rgba(12,10,9,0.25)]">
            <div className="mb-4 flex h-11 w-11 items-center justify-center rounded-xl bg-rose-50 text-rose-600">
              <Search className="h-5 w-5" />
            </div>
            <h3 className="text-lg font-bold text-slate-900">Quiero arrendar</h3>
            <ol className="mt-4 space-y-3 text-sm text-slate-600">
              <li className="flex gap-3"><span className="font-bold text-rose-600">01</span><span>Busca por comuna, categoría y modalidad.</span></li>
              <li className="flex gap-3"><span className="font-bold text-rose-600">02</span><span>Revisa disponibilidad, precios y condiciones del espacio.</span></li>
              <li className="flex gap-3"><span className="font-bold text-rose-600">03</span><span>Envía tu solicitud y consulta su estado en Mis reservas.</span></li>
            </ol>
            <button type="button" onClick={scrollToListings} className="mt-4 inline-flex min-h-[44px] items-center gap-2 text-sm font-bold text-rose-700 hover:text-rose-800">
              Explorar espacios <ArrowRight className="h-4 w-4" />
            </button>
          </motion.article>
          <motion.article variants={staggerChild} whileHover={{ y: -6 }} className="rounded-3xl border border-stone-200 bg-white p-7 shadow-sm transition-shadow duration-500 hover:shadow-[0_30px_60px_-25px_rgba(12,10,9,0.25)]">
            <div className="mb-4 flex h-11 w-11 items-center justify-center rounded-xl bg-slate-100 text-slate-700">
              <ListPlus className="h-5 w-5" />
            </div>
            <h3 className="text-lg font-bold text-slate-900">Quiero publicar</h3>
            <ol className="mt-4 space-y-3 text-sm text-slate-600">
              <li className="flex gap-3"><span className="font-bold text-slate-700">01</span><span>Crea tu cuenta e inicia la publicación.</span></li>
              <li className="flex gap-3"><span className="font-bold text-slate-700">02</span><span>Agrega información, precios, fotos y disponibilidad reales.</span></li>
              <li className="flex gap-3"><span className="font-bold text-slate-700">03</span><span>Administra tu espacio y las solicitudes desde tu panel.</span></li>
            </ol>
            <button type="button" onClick={handlePublishSpace} className="mt-4 inline-flex min-h-[44px] items-center gap-2 text-sm font-bold text-slate-800 hover:text-rose-700">
              Publicar un espacio <ArrowRight className="h-4 w-4" />
            </button>
          </motion.article>
        </Stagger>
        <Reveal className="flex items-start gap-3 rounded-2xl border border-amber-200 bg-amber-50/70 p-4 text-sm text-amber-950">
          <CalendarCheck2 className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" />
          <p>Antes de reservar, revisa las condiciones indicadas en cada publicación. La disponibilidad y los detalles pueden variar según el espacio.</p>
        </Reveal>
      </section>

      <Suspense fallback={null}>
        {isBookingOpen && (
          <BookingModal
            space={selectedSpace}
            isOpen={isBookingOpen}
            onClose={() => setIsBookingOpen(false)}
            onSuccess={handleBookingSuccess}
            onOpenAuth={onOpenAuth}
          />
        )}
        {isContractOpen && (
          <ContractModal
            contract={createdContract}
            isOpen={isContractOpen}
            onClose={() => setIsContractOpen(false)}
          />
        )}
      </Suspense>
    </div>
  );
};
