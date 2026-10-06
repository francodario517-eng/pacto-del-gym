-- Pacto del Gym: eliminar participantes (06-10)
-- Admin: eliminar para siempre a alguien que ya no va. Borra la cuenta (auth.users) y,
-- en cascada, su perfil, marcas, ubicaciones, justificados y multas. No se puede deshacer:
-- para conservar la historia está "Dar de baja". No borra al que llama ni a otro organizador.
create or replace function public.admin_delete_member(p_member uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare
  p public.profiles;
begin
  if not public.is_admin() then raise exception 'Sólo el organizador puede eliminar participantes.'; end if;
  if p_member = auth.uid() then raise exception 'No te podés eliminar a vos mismo.'; end if;
  select * into p from public.profiles where id = p_member;
  if not found then raise exception 'No existe ese participante.'; end if;
  if p.is_admin then raise exception 'No se puede eliminar a otro organizador.'; end if;
  delete from auth.users where id = p_member;
  -- Por si la cuenta ya no estaba, que no quede el perfil suelto.
  delete from public.profiles where id = p_member;
  -- Libera también una invitación pendiente con ese usuario, si la hubiera.
  delete from public.invites where username = p.username;
  return p.username;
end $$;

revoke all on function public.admin_delete_member(uuid) from public, anon;
grant execute on function public.admin_delete_member(uuid) to authenticated;

-- Tiene que dar true: el organizador puede borrar cuentas.
select has_table_privilege('postgres', 'auth.users', 'DELETE') as puede_borrar;
