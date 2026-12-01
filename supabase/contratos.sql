-- =====================================================================
-- Contratos Ruta 90 · Supabase (proyecto qmlablexhzpdfhzbjmmp)
-- Correr completo en SQL Editor. Es idempotente: se puede volver a correr.
--
-- Flujo:
--   GHL (venta) --POST--> rpc/contrato_registrar   (crea/actualiza el contrato pendiente)
--   Cliente abre pages/contrato?c=<contact_id> --> rpc/contrato_get
--   Cliente firma: sube PDF a storage/contratos/<contact_id>/<uuid>.pdf --> rpc/contrato_firmar
--   contrato_firmar --pg_net--> inbound webhook GHL "Contrato · 2 Firmado"
-- =====================================================================

create extension if not exists pg_net;

-- ---------- Tablas ----------
create table if not exists public.contratos (
  contact_id        text primary key,               -- id del contacto en GHL
  numero            text unique,                    -- R90-AAMMDD-XXXXX (se asigna al firmar)
  estado            text not null default 'pendiente' check (estado in ('pendiente','firmado','anulado')),
  -- datos que manda GHL
  nombre text, email text, telefono text, pais text, direccion text, closer text,
  modalidad text, valor_total numeric, monto_cobrado numeric, monto_reserva numeric, metodo text,
  saldo_vence date,
  acelerador_override text,                          -- 'Sí' | 'No' | null (auto)
  fecha_venta       timestamptz not null default now(),
  -- condiciones calculadas
  plan              text,                            -- U2500 | U3000 | U2000 | Uxxxx | C2 | C3 | C3_700 | P1500 | R500 | R600 | R700
  bono_analizador   boolean not null default false,
  bono_acelerador   boolean not null default false,
  fundador          boolean not null default false,
  -- firma
  cliente_nombre text, cliente_doc_tipo text, cliente_doc_num text, cliente_direccion text,
  cliente_pais text, cliente_email text, cliente_telefono text,
  firmado_at timestamptz, firma_ip text, firma_ua text, firma_tz text, nombre_escrito text,
  hash_sha256 text, pdf_path text, version text,
  creado_at timestamptz not null default now(),
  actualizado_at timestamptz not null default now()
);
alter table public.contratos enable row level security;   -- sin policies: solo se accede por las funciones

create table if not exists public.contrato_config (clave text primary key, valor text not null);
alter table public.contrato_config enable row level security;
insert into public.contrato_config values
  ('ghl_key', replace(gen_random_uuid()::text,'-','')),   -- clave que GHL manda en customData.key
  ('ghl_webhook_firmado', '')                             -- URL del inbound webhook del workflow "Contrato · 2 Firmado"
on conflict (clave) do nothing;

-- Si existe la tabla de usuarios del dashboard, los admins pueden ver los contratos desde el dashboard
do $$ begin
  if exists (select 1 from information_schema.tables where table_schema='public' and table_name='app_users') then
    execute 'drop policy if exists contratos_admin_read on public.contratos';
    execute $p$create policy contratos_admin_read on public.contratos for select to authenticated
             using (exists (select 1 from public.app_users u where lower(u.email)=lower(auth.jwt()->>'email') and u.rol='admin'))$p$;
  end if;
end $$;

-- ---------- Helpers ----------
create or replace function public._num(t text) returns numeric language sql immutable as $$
  select nullif(regexp_replace(coalesce(t,''),'[^0-9.]','','g'),'')::numeric
$$;

create or replace function public._date(t text) returns date language plpgsql immutable as $$
begin
  if public._txt(t) is null then return null; end if;
  return trim(t)::date;
exception when others then return null;
end $$;

-- GHL manda "null" (texto) cuando un campo está vacío: se trata como vacío
create or replace function public._txt(t text) returns text language sql immutable as $$
  select case when lower(trim(coalesce(t,''))) in ('','null','undefined') then null else trim(t) end
$$;

create or replace function public._ts(t text) returns timestamptz language plpgsql immutable as $$
begin
  if public._txt(t) is null then return null; end if;
  return trim(t)::timestamptz;
exception when others then return null;
end $$;

create or replace function public._cfg(k text) returns text language sql stable security definer set search_path=public as $$
  select valor from public.contrato_config where clave=k
$$;
revoke all on function public._cfg(text) from public, anon, authenticated;

-- Plan + link de pago + bonos según la venta
create or replace function public._contrato_calcular(c public.contratos) returns public.contratos
language plpgsql security definer set search_path=public as $$
declare
  m text := lower(coalesce(c.modalidad,''));
  -- ventanas (hora Colombia = UTC-5)
  fin_analizador timestamptz := '2026-11-30 04:59:59+00';   -- domingo 29-nov 11:59 PM COL
  fin_fundador   timestamptz := '2026-12-05 04:59:59+00';   -- viernes 4-dic 11:59 PM COL
  n_acel int;
begin
  if coalesce(c.monto_reserva,0) > 0 and (m = '' or m like 'reserva%') then
    c.plan := 'R' || c.monto_reserva::int;
  elsif m like 'pago%nico%' then
    c.plan := 'U' || coalesce(c.valor_total,0)::int;
  elsif m like '2%cuota%' then
    c.plan := 'C2';
  elsif m like '3%cuota%' and coalesce(c.valor_total,0) = 2100 then
    c.plan := 'C3_700';                                   -- 3 × $700
  elsif (m like '3%cuota%' and coalesce(c.valor_total,0) = 2500 and coalesce(c.monto_cobrado,0) = 1500)
        or replace(m,',','') like '%1500%500%' then
    c.plan := 'P1500';                                    -- $1,500 + 2 × $500
  elsif m like '3%cuota%' then
    c.plan := 'C3';
  else
    c.plan := null;
  end if;

  c.bono_analizador := c.fecha_venta <= fin_analizador;
  c.fundador        := c.fecha_venta <= fin_fundador;

  if c.acelerador_override ilike 's%' then c.bono_acelerador := true;
  elsif c.acelerador_override ilike 'n%' then c.bono_acelerador := false;
  elsif not coalesce(c.bono_acelerador,false) then
    select count(*) into n_acel from public.contratos where bono_acelerador and contact_id <> c.contact_id and estado <> 'anulado';
    c.bono_acelerador := c.fecha_venta <= fin_fundador and n_acel < 5;   -- los 5 primeros
  end if;
  return c;
end $$;

create or replace function public._contrato_link_pago(p text) returns text language sql immutable as $$
  select case p
    when 'U2500' then 'https://link.fastpaydirect.com/payment-link/6b05d08b906a8b62055d955c'
    when 'U3000' then 'https://link.fastpaydirect.com/payment-link/6b05d0b121a48a3872d28f68'
    when 'U2000' then 'https://link.fastpaydirect.com/payment-link/6b0a3afb21a48a3872d2a08b'
    when 'C2'    then 'https://link.fastpaydirect.com/payment-link/6b05d138906a8b62055d955f'
    when 'C3'    then 'https://link.fastpaydirect.com/payment-link/6b05d10a906a8b62055d955e'
    when 'C3_700' then 'https://link.fastpaydirect.com/payment-link/6b0da9cb906a8b62055db077'
    when 'P1500' then 'https://link.fastpaydirect.com/payment-link/6b0ed198906a8b62055db672'
    when 'R500'  then 'https://link.fastpaydirect.com/payment-link/6b05d15521a48a3872d28f6a'
    when 'R600'  then 'https://link.fastpaydirect.com/payment-link/6b05d17221a48a3872d28f6b'
    when 'R700'  then 'https://link.fastpaydirect.com/payment-link/6b05d18d21a48a3872d28f6c'
    else '' end
$$;

create or replace function public._contrato_pdf_url(path text) returns text language sql immutable as $$
  select case when path is null then '' else 'https://qmlablexhzpdfhzbjmmp.supabase.co/storage/v1/object/public/contratos/' || path end
$$;

-- ---------- 1) GHL registra / actualiza la venta ----------
-- Body = payload estándar del Webhook de GHL; los datos van en customData.
create or replace function public.contrato_registrar(jsonb) returns jsonb
language plpgsql security definer set search_path=public as $$
declare
  p jsonb := $1;
  d jsonb := coalesce($1->'customData', $1);
  cid text := coalesce(_txt(d->>'contact_id'), _txt(p->>'contact_id'), _txt(p->>'id'));
  c public.contratos;
begin
  if coalesce(d->>'key', p->>'key','') <> _cfg('ghl_key') then
    raise exception 'clave inválida' using errcode = '42501';
  end if;
  if cid is null then raise exception 'falta contact_id'; end if;

  select * into c from public.contratos where contact_id = cid;
  if found and c.estado = 'firmado' then
    return jsonb_build_object('ok', true, 'estado', 'firmado', 'numero', c.numero);
  end if;
  if not found then c.contact_id := cid; c.estado := 'pendiente'; c.fecha_venta := now(); c.creado_at := now(); end if;

  c.nombre        := coalesce(_txt(d->>'nombre'), _txt(p->>'full_name'), c.nombre);
  c.email         := coalesce(_txt(d->>'email'), _txt(p->>'email'), c.email);
  c.telefono      := coalesce(_txt(d->>'telefono'), _txt(p->>'phone'), c.telefono);
  c.pais          := coalesce(_txt(d->>'pais'), _txt(p->>'country'), c.pais);
  c.direccion     := coalesce(_txt(d->>'direccion'), _txt(p->>'full_address'), c.direccion);
  c.closer        := coalesce(_txt(d->>'closer'), c.closer);
  c.modalidad     := coalesce(_txt(d->>'modalidad'), c.modalidad);
  c.valor_total   := coalesce(_num(d->>'valor_total'), c.valor_total);
  c.monto_cobrado := coalesce(_num(d->>'monto_cobrado'), c.monto_cobrado);
  c.monto_reserva := coalesce(_num(d->>'monto_reserva'), c.monto_reserva);
  c.metodo        := coalesce(_txt(d->>'metodo'), c.metodo);
  c.saldo_vence   := coalesce(_date(d->>'saldo_vence'), c.saldo_vence);
  c.acelerador_override := coalesce(_txt(d->>'acelerador'), c.acelerador_override);
  -- fecha real de la venta (opcional): los bonos se calculan con ella, no con la del registro
  c.fecha_venta   := coalesce(_ts(d->>'fecha_venta'), c.fecha_venta);
  c.actualizado_at := now();
  c := _contrato_calcular(c);

  insert into public.contratos values (c.*)
  on conflict (contact_id) do update set
    nombre=excluded.nombre, email=excluded.email, telefono=excluded.telefono, pais=excluded.pais, direccion=excluded.direccion,
    closer=excluded.closer, modalidad=excluded.modalidad, valor_total=excluded.valor_total, monto_cobrado=excluded.monto_cobrado,
    monto_reserva=excluded.monto_reserva, metodo=excluded.metodo, saldo_vence=excluded.saldo_vence,
    acelerador_override=excluded.acelerador_override, plan=excluded.plan, bono_analizador=excluded.bono_analizador,
    bono_acelerador=excluded.bono_acelerador, fundador=excluded.fundador, fecha_venta=excluded.fecha_venta, actualizado_at=now();

  return jsonb_build_object('ok', true, 'estado', 'pendiente', 'plan', c.plan,
    'link', 'https://evo-launch.agency/pages/contrato?c=' || cid);
end $$;

-- ---------- 2) La página lee el contrato ----------
create or replace function public.contrato_get(p_cid text) returns jsonb
language sql stable security definer set search_path=public as $$
  select case when c.contact_id is null then null else jsonb_build_object(
    'contact_id', c.contact_id, 'estado', c.estado, 'numero', c.numero,
    'nombre', c.nombre, 'email', c.email, 'telefono', c.telefono, 'pais', c.pais, 'direccion', c.direccion,
    'plan', c.plan, 'modalidad', c.modalidad, 'valor_total', c.valor_total, 'monto_cobrado', c.monto_cobrado,
    'monto_reserva', c.monto_reserva, 'metodo', c.metodo, 'saldo_vence', c.saldo_vence,
    'bono_analizador', c.bono_analizador, 'bono_acelerador', c.bono_acelerador, 'fundador', c.fundador,
    'fecha_venta', c.fecha_venta, 'firmado_at', c.firmado_at,
    'pdf_url', case when c.estado='firmado' then _contrato_pdf_url(c.pdf_path) else null end,
    'link_pago', _contrato_link_pago(c.plan)
  ) end
  from (select 1) x left join public.contratos c on c.contact_id = p_cid and c.estado <> 'anulado'
$$;

-- ¿Se puede subir el PDF de este contacto? (lo usa la policy de storage)
create or replace function public.contrato_pendiente(p_cid text) returns boolean
language sql stable security definer set search_path=public as $$
  select exists (select 1 from public.contratos where contact_id = p_cid and estado = 'pendiente')
$$;

-- ---------- 3) La página registra la firma ----------
create or replace function public.contrato_firmar(p jsonb) returns jsonb
language plpgsql security definer set search_path=public, storage as $$
declare
  cid text := p->>'contact_id';
  c public.contratos;
  hdr json := nullif(current_setting('request.headers', true),'')::json;
  ip text := split_part(coalesce(hdr->>'x-forwarded-for', hdr->>'cf-connecting-ip', ''), ',', 1);
  wh text := _cfg('ghl_webhook_firmado');
  pago_pend boolean;
begin
  select * into c from public.contratos where contact_id = cid for update;
  if not found then raise exception 'contrato no encontrado'; end if;
  if c.estado <> 'pendiente' then raise exception 'el contrato ya fue firmado'; end if;
  if coalesce(p->>'pdf_path','') not like cid || '/%' or not exists (
       select 1 from storage.objects o where o.bucket_id = 'contratos' and o.name = p->>'pdf_path') then
    raise exception 'PDF no encontrado';
  end if;
  if length(coalesce(p->>'doc_num','')) < 4 or length(coalesce(p->>'nombre','')) < 5 then
    raise exception 'datos del cliente incompletos';
  end if;

  update public.contratos set
    estado='firmado', numero=p->>'numero', firmado_at=now(), firma_ip=nullif(trim(ip),''),
    firma_ua=left(p->>'ua',400), firma_tz=p->>'tz', nombre_escrito=p->>'nombre_escrito',
    hash_sha256=p->>'hash', pdf_path=p->>'pdf_path', version=p->>'version',
    cliente_nombre=p->>'nombre', cliente_doc_tipo=p->>'doc_tipo', cliente_doc_num=p->>'doc_num',
    cliente_direccion=p->>'direccion', cliente_pais=p->>'pais', cliente_email=p->>'email', cliente_telefono=p->>'telefono',
    actualizado_at=now()
  where contact_id = cid
  returning * into c;

  pago_pend := coalesce(c.monto_cobrado,0) <= 0;

  if coalesce(wh,'') like 'http%' then
    perform net.http_post(
      url := wh,
      body := jsonb_build_object(
        'contact_id', c.contact_id, 'numero', c.numero, 'estado', c.estado,
        'nombre', c.cliente_nombre, 'email', coalesce(c.cliente_email, c.email), 'telefono', coalesce(nullif(c.cliente_telefono,''), c.telefono),
        'plan', c.plan, 'modalidad', c.modalidad, 'valor_total', c.valor_total,
        'pago_pendiente', case when pago_pend then 'si' else 'no' end,
        'link_pago', case when pago_pend then _contrato_link_pago(c.plan) else '' end,
        'pdf_url', _contrato_pdf_url(c.pdf_path), 'hash', c.hash_sha256,
        'firmado_at', to_char(c.firmado_at at time zone 'America/Bogota','YYYY-MM-DD HH24:MI'),
        'bono_analizador', c.bono_analizador, 'bono_acelerador', c.bono_acelerador, 'fundador', c.fundador
      ),
      headers := '{"Content-Type":"application/json"}'::jsonb
    );
  end if;

  return jsonb_build_object('ok', true, 'numero', c.numero, 'pdf_url', _contrato_pdf_url(c.pdf_path),
                            'link_pago', case when pago_pend then _contrato_link_pago(c.plan) else '' end);
end $$;

-- ---------- Permisos ----------
revoke all on function public._contrato_calcular(public.contratos) from public, anon, authenticated;
revoke all on function public.contrato_registrar(jsonb) from public;
grant execute on function public.contrato_registrar(jsonb) to anon;           -- protegida por ghl_key
grant execute on function public.contrato_get(text) to anon, authenticated;
grant execute on function public.contrato_pendiente(text) to anon, authenticated;
grant execute on function public.contrato_firmar(jsonb) to anon, authenticated;

-- ---------- Storage: copias firmadas ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('contratos', 'contratos', true, 15728640, array['application/pdf'])
on conflict (id) do update set public = true, file_size_limit = 15728640, allowed_mime_types = array['application/pdf'];
-- público = descarga solo con la URL exacta (<contact_id>/<uuid>.pdf). Sin policy de SELECT nadie puede listar.

drop policy if exists contratos_subir_pdf on storage.objects;
create policy contratos_subir_pdf on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'contratos' and public.contrato_pendiente((storage.foldername(name))[1]));

notify pgrst, 'reload schema';

-- ---------- Ver la clave para GHL ----------
select clave, valor from public.contrato_config;
