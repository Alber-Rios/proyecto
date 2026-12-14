import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Search,
  MapPin,
  Map as MapIcon,
  Building,
  ChevronLeft,
  ChevronRight,
  RotateCcw,
  Sun,
  Building2,
  Clock,
  Layers,
  X,
  Maximize2
} from 'lucide-react';
import { ACTIVE_CATEGORIES, getCategoryInfo } from '../utils/spaceCategories.ts';
import { COMMUNES_BY_REGION, regionOfCommune } from '../data/chileCommunes.ts';
import type { Space } from '../types.ts';

export type RateFilter = 'all' | 'hour' | 'day' | 'month';

/** Valor de los selectores de región y comuna cuando no hay filtro. */
export const ALL_LOCATIONS = 'all';

/** Región de un espacio: la guardada o, si falta, la que corresponde a su comuna. */
export function spaceRegion(space: Pick<Space, 'region' | 'commune'>): string {
  return space.region?.trim() || regionOfCommune(space.commune) || 'Sin región';
}

interface SpaceFiltersProps {
  searchTerm: string;
  onSearchChange: (value: string) => void;
  selectedCategory: string;
  onCategoryChange: (category: string) => void;
  selectedEnvironment: 'all' | 'abierto' | 'cerrado';
  onEnvironmentChange: (env: 'all' | 'abierto' | 'cerrado') => void;
  selectedRateModality: RateFilter;
  onRateModalityChange: (rate: RateFilter) => void;
  selectedRegion: string;
  onRegionChange: (region: string) => void;
  selectedCommune: string;
  onCommuneChange: (commune: string) => void;
  /** Espacios activos del catálogo: definen qué regiones y comunas tienen oferta. */
  availableSpaces: Space[];
  /** Cantidad de espacios por categoría con el resto de los filtros aplicados. */
  categoryCounts: Record<string, number>;
  maxPriceClp?: number;
  onMaxPriceChange?: (price: number) => void;
  minSurfaceM2: number;
  onMinSurfaceChange: (m2: number) => void;
  onReset: () => void;
}


export const SpaceFilters: React.FC<SpaceFiltersProps> = ({
  searchTerm,
  onSearchChange,
  selectedCategory,
  onCategoryChange,
  selectedEnvironment,
  onEnvironmentChange,
  selectedRateModality,
  onRateModalityChange,
  selectedRegion,
  onRegionChange,
  selectedCommune,
  onCommuneChange,
  availableSpaces,
  categoryCounts,
  minSurfaceM2,
  onMinSurfaceChange,
  onReset,
}) => {
  // Contar filtros activos distintos a los valores por defecto
  const activeFiltersCount = [
    searchTerm.trim() !== '',
    selectedCategory !== 'all',
    selectedEnvironment !== 'all',
    selectedRateModality !== 'all',
    selectedRegion !== ALL_LOCATIONS,
    selectedCommune !== ALL_LOCATIONS,
    minSurfaceM2 > 10,
  ].filter(Boolean).length;

  // Regiones (de norte a sur) con la cantidad de espacios publicados en cada una.
  const regionOptions = useMemo(() => {
    const counts = new Map<string, number>();
    availableSpaces.forEach((sp) => {
      const r = spaceRegion(sp);
      counts.set(r, (counts.get(r) ?? 0) + 1);
    });
    const known = Object.keys(COMMUNES_BY_REGION).map((r) => ({ region: r, count: counts.get(r) ?? 0 }));
    const extra = [...counts.keys()]
      .filter((r) => !(r in COMMUNES_BY_REGION))
      .map((r) => ({ region: r, count: counts.get(r) ?? 0 }));
    return [...known, ...extra];
  }, [availableSpaces]);

  // Comunas con espacios, agrupadas por región. Si hay región elegida, solo las de esa región.
  const communeGroups = useMemo(() => {
    const byRegion = new Map<string, Map<string, number>>();
    availableSpaces.forEach((sp) => {
      const r = spaceRegion(sp);
      if (selectedRegion !== ALL_LOCATIONS && r !== selectedRegion) return;
      const communes = byRegion.get(r) ?? new Map<string, number>();
      communes.set(sp.commune, (communes.get(sp.commune) ?? 0) + 1);
      byRegion.set(r, communes);
    });
    return regionOptions
      .filter((o) => byRegion.has(o.region))
      .map((o) => ({
        region: o.region,
        communes: [...byRegion.get(o.region)!.entries()]
          .map(([commune, count]) => ({ commune, count }))
          .sort((a, b) => a.commune.localeCompare(b.commune, 'es')),
      }));
  }, [availableSpaces, selectedRegion, regionOptions]);

  const totalInScope = Object.values(categoryCounts).reduce((a, b) => a + b, 0);

  // Solo se muestran las categorías con espacios disponibles (y la elegida, aunque quede en 0).
  const categories = useMemo(() => {
    const present = ACTIVE_CATEGORIES.filter((c) => (categoryCounts[c.id] ?? 0) > 0 || c.id === selectedCategory);
    // Categorías antiguas que aún tienen espacios publicados.
    Object.keys(categoryCounts).forEach((id) => {
      if (categoryCounts[id] > 0 && !present.some((c) => c.id === id)) present.push(getCategoryInfo(id));
    });
    return [
      { id: 'all', label: 'Todos los espacios', icon: Building as React.ComponentType<{ className?: string }>, count: totalInScope },
      ...present
        .map((c) => ({ id: c.id as string, label: c.plural, icon: c.icon as React.ComponentType<{ className?: string }>, count: categoryCounts[c.id] ?? 0 }))
        .sort((a, b) => b.count - a.count),
    ];
  }, [categoryCounts, selectedCategory, totalInScope]);

  // Flechas para desplazar la fila de categorías.
  const railRef = useRef<HTMLDivElement>(null);
  const [canScrollLeft, setCanScrollLeft] = useState(false);
  const [canScrollRight, setCanScrollRight] = useState(false);

  const updateArrows = useCallback(() => {
    const el = railRef.current;
    if (!el) return;
    setCanScrollLeft(el.scrollLeft > 4);
    setCanScrollRight(el.scrollLeft + el.clientWidth < el.scrollWidth - 4);
  }, []);

  useEffect(() => {
    updateArrows();
    const el = railRef.current;
    if (!el) return;
    const ro = new ResizeObserver(updateArrows);
    ro.observe(el);
    return () => ro.disconnect();
  }, [updateArrows, categories.length]);

  const scrollRail = (direction: 1 | -1) => {
    const el = railRef.current;
    if (!el) return;
    el.scrollBy({ left: direction * Math.max(200, el.clientWidth * 0.7), behavior: 'smooth' });
  };

  const handleRegionChange = (region: string) => {
    onRegionChange(region);
    // La comuna elegida deja de tener sentido si no pertenece a la nueva región.
    if (selectedCommune !== ALL_LOCATIONS && region !== ALL_LOCATIONS) {
      const belongs = availableSpaces.some((sp) => sp.commune === selectedCommune && spaceRegion(sp) === region);
      if (!belongs) onCommuneChange(ALL_LOCATIONS);
    }
  };

  const handleCommuneChange = (commune: string) => {
    onCommuneChange(commune);
    // Al elegir una comuna se fija su región automáticamente.
    if (commune !== ALL_LOCATIONS) {
      const owner = communeGroups.find((g) => g.communes.some((c) => c.commune === commune));
      if (owner && owner.region !== selectedRegion) onRegionChange(owner.region);
    }
  };

  // En pantallas angostas los selectores usan textos más cortos para no cortarse.
  const [isNarrow, setIsNarrow] = useState(() => typeof window !== 'undefined' && window.matchMedia('(max-width: 639px)').matches);
  useEffect(() => {
    const mq = window.matchMedia('(max-width: 639px)');
    const onChange = () => setIsNarrow(mq.matches);
    mq.addEventListener('change', onChange);
    return () => mq.removeEventListener('change', onChange);
  }, []);

  const selectClass =
    'w-full pl-9 sm:pl-10 pr-7 sm:pr-8 py-2.5 sm:py-3 text-xs sm:text-sm bg-slate-50 hover:bg-slate-100/70 focus:bg-white border border-slate-200 rounded-2xl font-semibold text-slate-800 focus:outline-hidden focus:ring-2 focus:ring-rose-500 transition shadow-2xs appearance-none cursor-pointer truncate';

  return (
    <div className="bg-white rounded-3xl border border-slate-200 shadow-sm p-3 sm:p-5 space-y-4">
      {/* 1. FILA SUPERIOR: Búsqueda de texto, Selector de Comuna y Botón de Limpiar Filtros */}
      <div className="flex flex-col lg:flex-row items-stretch lg:items-center gap-2 sm:gap-3">
        {/* Input de Búsqueda */}
        <div className="relative flex-1 min-w-0">
          <Search className="w-4 h-4 text-slate-500 absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            id="search-space-input"
            aria-label="Buscar espacios"
            type="text"
            placeholder="Buscar por nombre, dirección o amenidad (ej. Fibra, Terraza)..."
            value={searchTerm}
            onChange={(e) => onSearchChange(e.target.value)}
            className="w-full pl-10 pr-10 py-2.5 sm:py-3 bg-slate-50 hover:bg-slate-100/70 focus:bg-white border border-slate-200 rounded-2xl text-sm text-slate-800 placeholder-slate-400 focus:outline-hidden focus:ring-2 focus:ring-rose-500 transition shadow-2xs"
          />
          {searchTerm && (
            <button
              type="button"
              onClick={() => onSearchChange('')}
              className="absolute right-3 top-1/2 -translate-y-1/2 p-1 text-slate-500 hover:text-slate-600 rounded-full hover:bg-slate-200 transition cursor-pointer"
              title="Limpiar búsqueda"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          )}
        </div>

        <div className="grid grid-cols-[1fr_1fr_auto] gap-2 sm:gap-3 lg:shrink-0">
        {/* Selector de Región */}
        <div className="relative min-w-0 lg:w-52">
          <MapIcon className="w-4 h-4 text-slate-500 absolute left-3 sm:left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" />
          <select
            id="select-region-filter"
            value={selectedRegion}
            onChange={(e) => handleRegionChange(e.target.value)}
            aria-label="Filtrar por región"
            className={selectClass}
          >
            <option value={ALL_LOCATIONS}>{isNarrow ? 'Región' : 'Todas las regiones'}</option>
            {regionOptions.map((o) => (
              <option key={o.region} value={o.region} disabled={o.count === 0 && o.region !== selectedRegion}>
                {o.region.replace(/^Región (de |del )?/, '')} {o.count > 0 ? `(${o.count})` : '— sin espacios'}
              </option>
            ))}
          </select>
          <div className="absolute right-2.5 sm:right-3.5 top-1/2 -translate-y-1/2 pointer-events-none text-slate-500 text-[10px] sm:text-xs font-bold">▼</div>
        </div>

        {/* Selector de Comuna: solo comunas con espacios, dentro de la región elegida */}
        <div className="relative min-w-0 lg:w-52">
          <MapPin className="w-4 h-4 text-slate-500 absolute left-3 sm:left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" />
          <select
            id="select-commune-filter"
            value={selectedCommune}
            onChange={(e) => handleCommuneChange(e.target.value)}
            aria-label="Filtrar por comuna"
            disabled={communeGroups.length === 0}
            className={`${selectClass} disabled:opacity-60 disabled:cursor-not-allowed`}
          >
            <option value={ALL_LOCATIONS}>{isNarrow ? 'Comuna' : 'Todas las comunas'}</option>
            {communeGroups.length === 1
              ? communeGroups[0].communes.map((c) => (
                  <option key={c.commune} value={c.commune}>
                    {c.commune} ({c.count})
                  </option>
                ))
              : communeGroups.map((g) => (
                  <optgroup key={g.region} label={g.region}>
                    {g.communes.map((c) => (
                      <option key={c.commune} value={c.commune}>
                        {c.commune} ({c.count})
                      </option>
                    ))}
                  </optgroup>
                ))}
          </select>
          <div className="absolute right-2.5 sm:right-3.5 top-1/2 -translate-y-1/2 pointer-events-none text-slate-500 text-[10px] sm:text-xs font-bold">▼</div>
        </div>

        {/* Botón Restablecer si hay filtros activos */}
        {activeFiltersCount > 0 ? (
          <button
            type="button"
            onClick={onReset}
            aria-label="Limpiar todos los filtros"
            className="px-3 sm:px-4 py-2.5 sm:py-3 rounded-2xl bg-rose-50 hover:bg-rose-100 text-rose-700 text-xs font-bold transition flex items-center justify-center gap-1.5 border border-rose-200 shadow-2xs cursor-pointer whitespace-nowrap"
            title="Limpiar todos los filtros"
          >
            <RotateCcw className="w-3.5 h-3.5" />
            <span className="hidden sm:inline">Restablecer </span><span>({activeFiltersCount})</span>
          </button>
        ) : (
          <button
            type="button"
            onClick={onReset}
            aria-label="Limpiar filtros"
            className="px-3 sm:px-4 py-2.5 sm:py-3 rounded-2xl bg-slate-50 hover:bg-slate-100 text-slate-600 hover:text-slate-800 text-xs font-medium transition flex items-center justify-center gap-1.5 border border-slate-200 cursor-pointer whitespace-nowrap"
          >
            <RotateCcw className="w-3.5 h-3.5" />
            <span className="hidden sm:inline">Limpiar</span>
          </button>
        )}
        </div>
      </div>

      {/* 2. FILA INTERMEDIA: Grid perfectamente alineado de 3 columnas (Modalidad, Entorno, Superficie) */}
      <div className="grid grid-cols-1 md:grid-cols-12 gap-3 pt-2 border-t border-slate-100">
        {/* Columna A: Modalidad de Tarifa (5 cols) */}
        <div className="md:col-span-5 bg-slate-50/80 p-3 rounded-2xl border border-slate-200/80 flex flex-col justify-between gap-2">
          <div className="flex items-center justify-between">
            <span className="text-xs font-bold text-slate-700 flex items-center gap-1.5">
              <Clock className="w-3.5 h-3.5 text-rose-500" />
              Modalidad de cobro:
            </span>
            <span className="text-xs font-semibold text-slate-600">
              {selectedRateModality === 'all' ? 'Todas' : selectedRateModality === 'hour' ? 'Por hora' : selectedRateModality === 'day' ? 'Por día' : 'Por mes'}
            </span>
          </div>

          <div className="grid grid-cols-4 gap-1 bg-white p-1 rounded-xl border border-slate-200 shadow-2xs">
            {[
              { id: 'all', label: 'Todas' },
              { id: 'hour', label: 'Por hora' },
              { id: 'day', label: 'Por día' },
              { id: 'month', label: 'Por mes' },
            ].map((item) => (
              <button
                key={item.id}
                type="button"
                onClick={() => onRateModalityChange(item.id as RateFilter)}
                className={`py-1.5 px-1 rounded-lg text-xs font-bold transition text-center cursor-pointer truncate ${
                  selectedRateModality === item.id
                    ? 'bg-rose-600 text-white shadow-xs'
                    : 'text-slate-600 hover:text-slate-900 hover:bg-slate-50'
                }`}
              >
                {item.label}
              </button>
            ))}
          </div>
        </div>

        {/* Columna B: Tipo de Entorno (4 cols) */}
        <div className="md:col-span-4 bg-slate-50/80 p-3 rounded-2xl border border-slate-200/80 flex flex-col justify-between gap-2">
          <div className="flex items-center justify-between">
            <span className="text-xs font-bold text-slate-700 flex items-center gap-1.5">
              <Layers className="w-3.5 h-3.5 text-indigo-500" />
              Entorno:
            </span>
            <span className="text-xs font-semibold text-slate-600">
              {selectedEnvironment === 'all' ? 'Todos' : selectedEnvironment === 'abierto' ? 'Abierto' : 'Cerrado'}
            </span>
          </div>

          <div className="grid grid-cols-3 gap-1 bg-white p-1 rounded-xl border border-slate-200 shadow-2xs">
            <button
              type="button"
              onClick={() => onEnvironmentChange('all')}
              className={`py-1.5 px-1 rounded-lg text-xs font-bold transition text-center cursor-pointer truncate ${
                selectedEnvironment === 'all'
                  ? 'bg-slate-900 text-white shadow-xs'
                  : 'text-slate-600 hover:text-slate-900 hover:bg-slate-50'
              }`}
            >
              Todos
            </button>
            <button
              type="button"
              onClick={() => onEnvironmentChange('abierto')}
              className={`py-1.5 px-1 rounded-lg text-xs font-bold transition text-center cursor-pointer flex items-center justify-center gap-1 truncate ${
                selectedEnvironment === 'abierto'
                  ? 'bg-amber-500 text-white shadow-xs'
                  : 'text-slate-600 hover:text-amber-800 hover:bg-slate-50'
              }`}
            >
              <Sun className="w-3 h-3 shrink-0" />
              <span className="truncate">Abierto</span>
            </button>
            <button
              type="button"
              onClick={() => onEnvironmentChange('cerrado')}
              className={`py-1.5 px-1 rounded-lg text-xs font-bold transition text-center cursor-pointer flex items-center justify-center gap-1 truncate ${
                selectedEnvironment === 'cerrado'
                  ? 'bg-slate-900 text-white shadow-xs'
                  : 'text-slate-600 hover:text-slate-900 hover:bg-slate-50'
              }`}
            >
              <Building2 className="w-3 h-3 shrink-0" />
              <span className="truncate">Techado</span>
            </button>
          </div>
        </div>

        {/* Columna C: Superficie Mínima (3 cols) */}
        <div className="md:col-span-3 bg-slate-50/80 p-3 rounded-2xl border border-slate-200/80 flex flex-col justify-between gap-2">
          <div className="flex items-center justify-between">
            <label htmlFor="surface-range-slider" className="text-xs font-bold text-slate-700 flex items-center gap-1.5">
              <Maximize2 className="w-3.5 h-3.5 text-emerald-600" />
              Superficie mínima:
            </label>
            <span className="text-xs font-bold text-emerald-700 bg-emerald-100/80 px-2 py-0.5 rounded-md border border-emerald-200">
              {minSurfaceM2} m²
            </span>
          </div>

          <div className="py-1 px-1 flex items-center">
            <input
              id="surface-range-slider"
              type="range"
              min="10"
              max="500"
              step="10"
              value={minSurfaceM2}
              onChange={(e) => onMinSurfaceChange(Number(e.target.value))}
              className="w-full h-2 bg-slate-200 rounded-lg appearance-none cursor-pointer accent-emerald-600"
            />
          </div>
        </div>
      </div>

      {/* 3. FILA INFERIOR: categorías con espacios disponibles, desplazables con flechas */}
      <div className="pt-2 border-t border-slate-100">
        <div className="relative">
          {canScrollLeft && (
            <>
              <div className="pointer-events-none absolute inset-y-0 left-0 w-16 bg-gradient-to-r from-white via-white/90 to-transparent z-10" />
              <button
                type="button"
                onClick={() => scrollRail(-1)}
                aria-label="Ver categorías anteriores"
                className="absolute left-0 top-1/2 -translate-y-1/2 z-20 w-9 h-9 rounded-full bg-white border border-slate-200 shadow-md flex items-center justify-center text-slate-700 hover:text-slate-900 hover:scale-105 active:scale-95 transition cursor-pointer"
              >
                <ChevronLeft className="w-4 h-4" />
              </button>
            </>
          )}

          <div
            ref={railRef}
            onScroll={updateArrows}
            className="flex items-center gap-1.5 overflow-x-auto py-1 max-w-full scrollbar-none scroll-smooth"
          >
            {categories.map((cat) => {
              const Icon = cat.icon;
              const isSelected = selectedCategory === cat.id;
              return (
                <button
                  key={cat.id}
                  type="button"
                  onClick={() => onCategoryChange(cat.id)}
                  aria-pressed={isSelected}
                  className={`px-3.5 py-2 rounded-xl text-xs font-bold whitespace-nowrap transition flex items-center gap-2 cursor-pointer shrink-0 ${
                    isSelected
                      ? 'bg-slate-900 text-white shadow-xs ring-1 ring-slate-900'
                      : 'bg-slate-50 hover:bg-slate-100 text-slate-700 border border-slate-200/80'
                  }`}
                >
                  <Icon className={`w-3.5 h-3.5 ${isSelected ? 'text-rose-400' : 'text-slate-500'}`} />
                  <span>{cat.label}</span>
                  <span
                    className={`min-w-5 px-1.5 py-0.5 rounded-md text-[10px] tabular-nums ${
                      isSelected ? 'bg-white/15 text-white' : 'bg-white text-slate-500 border border-slate-200'
                    }`}
                  >
                    {cat.count}
                  </span>
                </button>
              );
            })}
          </div>

          {canScrollRight && (
            <>
              <div className="pointer-events-none absolute inset-y-0 right-0 w-16 bg-gradient-to-l from-white via-white/90 to-transparent z-10" />
              <button
                type="button"
                onClick={() => scrollRail(1)}
                aria-label="Ver más categorías"
                className="absolute right-0 top-1/2 -translate-y-1/2 z-20 w-9 h-9 rounded-full bg-white border border-slate-200 shadow-md flex items-center justify-center text-slate-700 hover:text-slate-900 hover:scale-105 active:scale-95 transition cursor-pointer"
              >
                <ChevronRight className="w-4 h-4" />
              </button>
            </>
          )}
        </div>
        {categories.length <= 1 && (
          <p className="pt-2 text-xs text-slate-500">No hay espacios publicados en esta ubicación todavía.</p>
        )}
      </div>
    </div>
  );
};
