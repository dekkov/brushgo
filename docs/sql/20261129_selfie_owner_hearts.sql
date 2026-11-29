-- Apply after 20261127_web_push.sql. Self-hearts never enter the push queue.
begin;

alter table brushy_private.selfie_hearts alter column friendship_id drop not null;

drop trigger queue_heart_push on brushy_private.selfie_hearts;
create trigger queue_heart_push after insert on brushy_private.selfie_hearts
  for each row when (new.friendship_id is not null)
  execute function brushy_private.queue_social_push();

create or replace function brushy_private.heart_summary(viewer uuid, brushing uuid, photo_revision uuid)
returns jsonb language sql stable set search_path = pg_catalog, brushy_private, pg_temp as $$
  select jsonb_build_object(
    'names', coalesce(jsonb_agg(coalesce(p.display_name, 'Selfie owner')
      order by coalesce(p.display_name, 'Selfie owner'), h.reactor_id), '[]'),
    'hearted', coalesce(bool_or(h.reactor_id = viewer), false),
    'owner_can_heart', true
  )
  from brushy_private.selfie_hearts h
  left join brushy_private.profiles p on p.id = h.reactor_id
  where h.brushing_id = brushing and h.revision = photo_revision
    and brushy_private.can_read(h.reactor_id, brushing)
$$;

alter function public.brushy_social(text,jsonb) set schema brushy_private;
alter function brushy_private.brushy_social(text,jsonb) rename to social_before_owner_hearts;
revoke all on function brushy_private.social_before_owner_hearts(text,jsonb) from public, anon, authenticated;

create function public.brushy_social(p_action text, p_data jsonb default '{}')
returns jsonb language plpgsql security definer
set search_path = pg_catalog, brushy_private, pg_temp as $$
declare
  me uuid := auth.uid();
  photo_id uuid;
  photo_revision uuid;
begin
  if p_action is distinct from 'set_heart' then
    return brushy_private.social_before_owner_hearts(p_action,p_data);
  end if;
  if me is null or not exists (select 1 from auth.users where id = me) then
    raise exception 'Authentication required';
  end if;
  perform brushy_private.validate_payload(p_data, array['id','revision','hearted'], array['id','revision','hearted']);
  if jsonb_typeof(p_data->'id') <> 'string' or jsonb_typeof(p_data->'revision') <> 'string'
    or jsonb_typeof(p_data->'hearted') <> 'boolean' then
    raise exception 'Invalid heart payload';
  end if;
  photo_id := (p_data->>'id')::uuid;
  photo_revision := (p_data->>'revision')::uuid;
  perform 1 from public.brushings b
    where b.id = photo_id and b.revision = photo_revision and b.user_id = me for update;
  if not found then
    return brushy_private.social_before_owner_hearts(p_action,p_data);
  end if;

  if (p_data->>'hearted')::boolean then
    insert into brushy_private.selfie_hearts (brushing_id,revision,reactor_id)
      values (photo_id,photo_revision,me) on conflict do nothing;
  else
    delete from brushy_private.selfie_hearts h
      where h.brushing_id = photo_id and h.revision = photo_revision and h.reactor_id = me;
  end if;
  return brushy_private.heart_summary(me,photo_id,photo_revision);
end $$;

revoke all on function public.brushy_social(text,jsonb) from public, anon, authenticated;
grant execute on function public.brushy_social(text,jsonb) to authenticated;

commit;
