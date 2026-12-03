-- Reabrir un contrato firmado para que el cliente vuelva a firmar (p. ej. su copia en PDF salió dañada).
-- La firma anterior NO se borra: el registro completo queda archivado en contratos_firmas_previas
-- y su PDF sigue en Storage. Solo se ejecuta desde el editor SQL (sin acceso público).

create table if not exists public.contratos_firmas_previas (
  id           bigserial primary key,
  contact_id   text not null,
  numero       text,
  motivo       text,
  registro     jsonb not null,          -- fila completa de contratos tal como estaba al reabrir
  archivado_at timestamptz not null default now()
);
alter table public.contratos_firmas_previas enable row level security;  -- sin policies

create or replace function public.contrato_reabrir(p_cid text, p_motivo text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c public.contratos;
begin
  select * into c from public.contratos where contact_id = p_cid for update;
  if not found then raise exception 'no existe contrato para %', p_cid; end if;
  if c.estado <> 'firmado' then raise exception 'el contrato % no está firmado (estado: %)', p_cid, c.estado; end if;

  insert into public.contratos_firmas_previas(contact_id, numero, motivo, registro)
  values (c.contact_id, c.numero, p_motivo, to_jsonb(c));

  update public.contratos set
    estado='pendiente', numero=null, firmado_at=null, firma_ip=null, firma_ua=null, firma_tz=null,
    nombre_escrito=null, hash_sha256=null, pdf_path=null, version=null,
    cliente_nombre=null, cliente_doc_tipo=null, cliente_doc_num=null, cliente_direccion=null,
    cliente_pais=null, cliente_email=null, cliente_telefono=null, actualizado_at=now()
  where contact_id = p_cid;

  return jsonb_build_object('ok', true, 'contact_id', p_cid, 'numero_anterior', c.numero);
end $$;

revoke all on function public.contrato_reabrir(text, text) from public, anon, authenticated;
