begin;

alter table public.quizzes add column if not exists choice_set_count integer
  check (choice_set_count in (2, 3));

create table if not exists public.choice_papers (
  quiz_id uuid primary key references public.quizzes on delete cascade,
  papers jsonb not null,
  start_otp text,
  submit_otp text,
  released_at timestamptz
);

create table if not exists public.choice_attempts (
  id uuid primary key default gen_random_uuid(),
  quiz_id uuid not null references public.choice_papers on delete cascade,
  admission text not null,
  student_name text not null,
  paper integer not null,
  deadline timestamptz not null,
  submitted_at timestamptz,
  unique (quiz_id, admission)
);

create table if not exists public.choice_answers (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid not null references public.choice_attempts on delete cascade,
  question_id uuid not null,
  answer text not null,
  offline_mark integer not null check (offline_mark in (0, 1)),
  teacher_mark integer check (teacher_mark in (0, 1)),
  unique (attempt_id, question_id)
);

create table if not exists public.choice_votes (
  answer_id uuid references public.choice_answers on delete cascade,
  voter_admission text not null,
  vote integer not null check (vote in (-1, 1)),
  primary key (answer_id, voter_admission)
);

create table if not exists public.choice_teacher_votes (
  answer_id uuid primary key references public.choice_answers on delete cascade,
  vote integer not null check (vote in (-1, 1))
);

-- Preserve votes from installations that originally required a submitted attempt.
do $$
begin
  if exists (select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'choice_votes' and column_name = 'voter_id') then
    alter table public.choice_votes add column voter_admission text;
    update public.choice_votes v set voter_admission = a.admission
      from public.choice_attempts a where a.id = v.voter_id;
    alter table public.choice_votes drop constraint choice_votes_pkey;
    alter table public.choice_votes drop column voter_id;
    alter table public.choice_votes add primary key (answer_id, voter_admission);
  end if;
end;
$$;

alter table public.choice_papers enable row level security;
alter table public.choice_attempts enable row level security;
alter table public.choice_answers enable row level security;
alter table public.choice_votes enable row level security;
alter table public.choice_teacher_votes enable row level security;
revoke all on public.choice_papers, public.choice_attempts, public.choice_answers, public.choice_votes, public.choice_teacher_votes
  from public, anon, authenticated;

-- Student credentials must only be checked server-side.
do $$
begin
  if to_regclass('public.hostel_9_class_2026_27') is not null then
    revoke select on public.hostel_9_class_2026_27 from public, anon;
  end if;
  if to_regclass('public.students') is not null then
    revoke select on public.students from public, anon;
  end if;
end;
$$;

create or replace function public.choice_student_identity(p_admission text, p_phone text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  roster text;
  row_data jsonb;
  student jsonb;
  admission text := lower(btrim(p_admission));
  phone text := regexp_replace(p_phone, '[^0-9]', '', 'g');
begin
  if coalesce(admission, '') = '' or coalesce(phone, '') = '' then
    raise exception 'Enter your admission number and phone number.';
  end if;
  foreach roster in array array['hostel_9_class_2026_27', 'students'] loop
    if to_regclass(format('public.%I', roster)) is null then continue; end if;
    execute format('select to_jsonb(r) from public.%I r where lower(btrim(to_jsonb(r)->>%L)) = $1
      and right(regexp_replace(to_jsonb(r)->>%L, ''[^0-9]'', '''', ''g''), 10) = right($2, 10) limit 1',
      roster, case when roster = 'students' then 'admission_number' else 'ADMIN' end,
      case when roster = 'students' then 'phone_number' else 'PH-1' end)
      into row_data using admission, phone;
    if row_data is not null then
      student := jsonb_build_object(
        'admission_number', coalesce(row_data->>'admission_number', row_data->>'ADMIN'),
        'name', coalesce(row_data->>'name', row_data->>'STUDENT NAME', 'Student'),
        'grade_or_class', coalesce(row_data->>'grade_or_class', row_data->>'CLASS', '')
      );
      return student;
    end if;
  end loop;
  raise exception 'Admission number or phone number is incorrect.' using errcode = '42501';
end;
$$;

-- Regular quizzes keep their existing public question lookup. Choice papers use private snapshots.
drop policy if exists "Public read access to question bank" on public.question_bank;
create policy "Public read access to question bank" on public.question_bank for select
using (exists (select 1 from public.quiz_questions link where link.question_bank_id = question_bank.id));

create or replace function public.save_choice_quiz(p_quiz uuid, p_settings jsonb, p_papers jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  owner_id uuid := auth.uid();
  paper jsonb;
  snapshot jsonb;
  papers jsonb := '[]';
  set_count integer := jsonb_array_length(p_papers);
begin
  if owner_id is null then raise exception 'Teacher sign-in required.'; end if;
  if set_count is null or set_count not in (2, 3) then raise exception 'Create two or three papers.'; end if;
  if (p_settings->>'duration_minutes')::integer not between 1 and 180 then
    raise exception 'Enter a duration between 1 and 180 minutes.';
  end if;
  for paper in select value from jsonb_array_elements(p_papers) loop
    if jsonb_array_length(paper) = 0 then raise exception 'Each paper needs at least one question.'; end if;
    select jsonb_agg(to_jsonb(q) - 'teacher_id' order by item.pos)
    into snapshot
    from jsonb_array_elements_text(paper) with ordinality item(id, pos)
    join public.question_bank q on q.id = item.id::uuid and q.teacher_id = owner_id
    where upper(btrim(q.type)) in ('MCQ','FIB','FILL IN THE BLANKS','SHORT ANSWER','CODE','CODE TYPE',
      'HTML','CSS','JS','JAVASCRIPT','JAVA','CODESTUDIO','BLOCK CODING','BLOCK_CODING');
    if snapshot is null or jsonb_array_length(snapshot) <> jsonb_array_length(paper)
      or (select count(distinct value) from jsonb_array_elements_text(paper)) <> jsonb_array_length(paper) then
      raise exception 'Select distinct supported questions from your question bank for each paper.';
    end if;
    papers := papers || jsonb_build_array(snapshot);
  end loop;

  if p_quiz is null then
    insert into public.quizzes (teacher_id, title, access_code, duration_minutes, question_count,
      randomize_options, offline_mode, choice_set_count)
    values (owner_id, p_settings->>'title', p_settings->>'access_code', (p_settings->>'duration_minutes')::integer,
      (select max(jsonb_array_length(value)) from jsonb_array_elements(papers)),
      (p_settings->>'randomize_options')::boolean, (p_settings->>'offline_mode')::boolean,
      set_count) returning id into p_quiz;
  else
    perform 1 from public.quizzes where id = p_quiz and teacher_id = owner_id for update;
    if not found then raise exception 'Quiz not found.'; end if;
    if exists (select 1 from public.choice_attempts where quiz_id = p_quiz)
      or exists (select 1 from public.student_results where quiz_id = p_quiz)
      or exists (select 1 from public.choice_papers where quiz_id = p_quiz and released_at is not null) then
      raise exception 'This quiz has started. Create a new quiz to change its papers or settings.';
    end if;
    update public.quizzes set title = p_settings->>'title', access_code = p_settings->>'access_code',
      duration_minutes = (p_settings->>'duration_minutes')::integer,
      question_count = (select max(jsonb_array_length(value)) from jsonb_array_elements(papers)),
      rounds = 1, is_random = false, randomize_questions = false,
      randomize_options = (p_settings->>'randomize_options')::boolean,
      offline_mode = (p_settings->>'offline_mode')::boolean, start_otp = null,
      submit_otp = null, choice_set_count = set_count where id = p_quiz;
    delete from public.quiz_questions where quiz_id = p_quiz;
  end if;
  insert into public.choice_papers (quiz_id, papers, start_otp, submit_otp)
  values (p_quiz, papers, p_settings->>'start_otp', p_settings->>'submit_otp')
  on conflict (quiz_id) do update set papers = excluded.papers,
    start_otp = excluded.start_otp, submit_otp = excluded.submit_otp;
  return p_quiz;
end;
$$;

create or replace view public.choice_answer_counts as
select a.*,
  count(*) filter (where v.vote = 1) + coalesce((t.vote = 1)::integer, 0) as ups,
  count(*) filter (where v.vote = -1) + coalesce((t.vote = -1)::integer, 0) as downs,
  count(*) filter (where v.vote = 1) as peer_ups,
  count(*) filter (where v.vote = -1) as peer_downs,
  t.vote as teacher_vote
from public.choice_answers a
left join public.choice_votes v on v.answer_id = a.id
left join public.choice_teacher_votes t on t.answer_id = a.id
group by a.id, t.vote;

create or replace view public.choice_review_schedule as
select quiz_id, min(deadline) as entry_deadline, max(deadline) + interval '90 seconds' as review_at
from public.choice_attempts group by quiz_id;

create or replace view public.choice_grades as
select a.id, a.quiz_id, a.admission, a.student_name, a.paper, a.submitted_at, q.title,
  coalesce(p.released_at, case when s.review_at <= statement_timestamp() then s.review_at end) as released_at,
  count(c.id)::integer as attempted,
  coalesce(max(c.offline_mark), 0) as offline_grade,
  max(case when c.peer_ups + c.peer_downs > 0 then (c.peer_ups > c.peer_downs)::integer end) as peer_grade,
  max(c.teacher_mark) as teacher_grade,
  coalesce(max(coalesce(c.teacher_mark, case when c.peer_ups + c.peer_downs > 0 then (c.peer_ups > c.peer_downs)::integer end, c.offline_mark)), 0) as grade,
  coalesce(sum(c.ups - c.downs), 0)::integer as bonus,
  coalesce(sum(c.ups), 0)::integer as likes,
  coalesce(sum(c.downs), 0)::integer as dislikes
from public.choice_attempts a join public.quizzes q on q.id = a.quiz_id
join public.choice_papers p on p.quiz_id = a.quiz_id
left join public.choice_review_schedule s on s.quiz_id = a.quiz_id
left join public.choice_answer_counts c on c.attempt_id = a.id
where a.submitted_at is not null
group by a.id, q.title, p.released_at, s.review_at;

revoke all on public.choice_answer_counts, public.choice_grades, public.choice_review_schedule from public, anon, authenticated;

create or replace function public.choice_student_action(p_action text, p_admission text, p_phone text, p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  student jsonb := public.choice_student_identity(p_admission, p_phone);
  admission_key text := lower(btrim(student->>'admission_number'));
  q public.quizzes;
  a public.choice_attempts;
  config public.choice_papers;
  paper_questions jsonb;
  question jsonb;
  answer_text text;
  expected text;
  offline_mark integer;
  vote_value integer;
  destination uuid;
  entry_deadline timestamptz;
  review_at timestamptz;
  review_opens_at timestamptz;
begin
  if p_action = 'history' then
    return jsonb_build_object(
      'choice', coalesce((select jsonb_agg(to_jsonb(g) - 'admission' - 'student_name' order by submitted_at desc)
        from public.choice_grades g where g.admission = admission_key), '[]'::jsonb),
      'regular', coalesce((select jsonb_agg(jsonb_build_object('title', z.title, 'score', r.score,
        'total_questions', r.total_questions, 'submitted_at', r.completed_at) order by r.completed_at desc)
        from public.student_results r join public.quizzes z on z.id = r.quiz_id
        where lower(btrim(to_jsonb(r)->>'admission_number')) = admission_key), '[]'::jsonb));
  end if;

  if p_action = 'review' and p_payload ? 'access_code' then
    select * into q from public.quizzes
    where access_code = upper(btrim(p_payload->>'access_code')) for share;
  else
    select * into q from public.quizzes where id = (p_payload->>'quiz_id')::uuid for share;
  end if;
  select * into config from public.choice_papers where quiz_id = q.id;
  if not found then raise exception 'Choice quiz not found.'; end if;
  -- Serialize starts so the first attempt establishes one deadline for new entrants.
  if p_action = 'start' then
    select * into config from public.choice_papers where quiz_id = q.id for update;
  end if;
  select s.entry_deadline, s.review_at into entry_deadline, review_at
  from public.choice_review_schedule s where s.quiz_id = q.id;
  review_opens_at := coalesce(config.released_at, review_at);
  if review_at <= clock_timestamp() then
    config.released_at := coalesce(config.released_at, review_at);
  end if;
  select * into a from public.choice_attempts where quiz_id = q.id and admission = admission_key for update;

  if p_action = 'start' then
    if a.submitted_at is not null or config.released_at is not null then
      return jsonb_build_object('submitted', true);
    end if;
    if q.offline_mode and config.start_otp is distinct from (p_payload->>'otp') then raise exception 'Invalid Start OTP.'; end if;
    if a.id is null then
      if entry_deadline <= clock_timestamp() then raise exception 'The exam has ended. Peer review will open shortly.'; end if;
      insert into public.choice_attempts (quiz_id, admission, student_name, paper, deadline)
      values (q.id, admission_key, student->>'name', floor(random() * q.choice_set_count)::integer,
        coalesce(entry_deadline, clock_timestamp() + make_interval(mins => q.duration_minutes)))
      on conflict (quiz_id, admission) do nothing;
      select * into a from public.choice_attempts where quiz_id = q.id and admission = admission_key for update;
    end if;
    if a.submitted_at is not null then return jsonb_build_object('submitted', true); end if;
    return jsonb_build_object('paper', a.paper + 1, 'deadline', a.deadline, 'server_now', clock_timestamp(), 'questions',
      (select jsonb_agg(value - 'correct_option' order by pos)
        from jsonb_array_elements(config.papers->a.paper) with ordinality as questions(value, pos)));
  end if;

  if a.id is null and p_action = 'submit' then raise exception 'Start the quiz first.'; end if;
  paper_questions := config.papers->a.paper;

  if p_action = 'submit' then
    if a.submitted_at is not null then return jsonb_build_object('submitted', true); end if;
    if config.released_at is not null then raise exception 'This quiz is closed.'; end if;
    if q.offline_mode and config.submit_otp is distinct from (p_payload->>'otp') then raise exception 'Invalid Submit OTP.'; end if;
    if clock_timestamp() >= a.deadline + interval '90 seconds' then
      raise exception 'The submission window has ended.';
    end if;
    for question in select value from jsonb_array_elements(paper_questions) loop
      answer_text := p_payload->'answers'->>(question->>'id');
      if coalesce(answer_text, '') !~ '[^[:space:]]' then continue; end if;
      if length(answer_text) > 250000 then raise exception 'An answer exceeds the size limit.'; end if;
      expected := question->>'correct_option';
      offline_mark := case
        when upper(question->>'type') = 'MCQ' then (upper(btrim(answer_text)) = upper(btrim(expected)))::integer
        when upper(question->>'type') in ('FIB','FILL IN THE BLANKS','SHORT ANSWER') then
          (lower(regexp_replace(btrim(answer_text), '[[:space:]]+', ' ', 'g')) =
           lower(regexp_replace(btrim(expected), '[[:space:]]+', ' ', 'g')))::integer
        else (regexp_replace(answer_text, '^[[:space:]]+|[[:space:]]+$', '', 'g') =
              regexp_replace(expected, '^[[:space:]]+|[[:space:]]+$', '', 'g'))::integer
      end;
      insert into public.choice_answers (attempt_id, question_id, answer, offline_mark)
      values (a.id, (question->>'id')::uuid, answer_text, offline_mark);
    end loop;
    update public.choice_attempts set submitted_at = clock_timestamp() where id = a.id;
    return jsonb_build_object('submitted', true);
  end if;

  if p_action = 'vote' then
    if a.submitted_at is null and config.released_at is null then raise exception 'Peer review has not opened.'; end if;
    destination := (p_payload->>'answer_id')::uuid;
    vote_value := (p_payload->>'vote')::integer;
    if vote_value is null or vote_value not in (-1, 1) then raise exception 'Invalid vote.'; end if;
    if not exists (select 1 from public.choice_answers c join public.choice_attempts other on other.id = c.attempt_id
      where c.id = destination and other.quiz_id = q.id and other.admission <> admission_key
        and other.submitted_at is not null) then
      raise exception 'That answer cannot be reviewed.';
    end if;
    insert into public.choice_votes (answer_id, voter_admission, vote) values (destination, admission_key, vote_value)
    on conflict (answer_id, voter_admission) do update set vote = excluded.vote;
    return (select jsonb_build_object('ups', c.ups, 'downs', c.downs)
      from public.choice_answer_counts c where c.id = destination);
  end if;

  if p_action <> 'review' then raise exception 'Unknown student action.'; end if;
  if a.submitted_at is null and config.released_at is null then
    raise exception 'Peer review opens automatically after the exam submission window ends.';
  end if;
  return jsonb_build_object(
    'quiz_id', q.id,
    'title', q.title,
    'released_at', config.released_at,
    'review_opens_at', review_opens_at,
    'grade', (select to_jsonb(g) - 'admission' - 'student_name' from public.choice_grades g where g.id = a.id),
    'own', coalesce((select jsonb_agg(jsonb_build_object('question', item.value->>'question_text',
      'solution', case when c.id is not null or config.released_at is not null
        then item.value->>'correct_option' end,
      'answer', c.answer, 'offline_mark', c.offline_mark, 'teacher_mark', c.teacher_mark,
      'options', case when item.value->>'type' = 'MCQ' then jsonb_build_array(
        item.value->>'option_a', item.value->>'option_b', item.value->>'option_c', item.value->>'option_d') end)
      order by item.pos)
      from jsonb_array_elements(case when a.submitted_at is not null then paper_questions end) with ordinality item(value, pos)
      left join public.choice_answers c on c.attempt_id = a.id and c.question_id = (item.value->>'id')::uuid), '[]'::jsonb),
    'peers', case when a.submitted_at is not null or config.released_at is not null then coalesce((
      select jsonb_agg(jsonb_build_object('id', c.id, 'answer', c.answer, 'question', item->>'question_text',
        'solution', item->>'correct_option',
        'options', case when item->>'type' = 'MCQ' then jsonb_build_array(
          item->>'option_a', item->>'option_b', item->>'option_c', item->>'option_d') end,
        'vote', v.vote, 'ups', c.ups, 'downs', c.downs) order by c.id)
      from public.choice_answer_counts c join public.choice_attempts other on other.id = c.attempt_id
      cross join lateral jsonb_array_elements(config.papers->other.paper) item
      left join public.choice_votes v on v.answer_id = c.id and v.voter_admission = admission_key
      where other.quiz_id = q.id and other.id is distinct from a.id and other.submitted_at is not null
        and item->>'id' = c.question_id::text), '[]'::jsonb) end
  );
end;
$$;

create or replace function public.choice_teacher_action(p_quiz uuid, p_action text, p_payload jsonb default '{}')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  config public.choice_papers;
  review_at timestamptz;
  reaction integer;
begin
  perform 1 from public.quizzes where id = p_quiz and teacher_id = auth.uid() for update;
  if not found then raise exception 'Quiz not found.'; end if;
  select * into config from public.choice_papers where quiz_id = p_quiz;
  if not found then raise exception 'Choice quiz not found.'; end if;

  case p_action
    when 'papers' then return jsonb_build_object('start_otp', config.start_otp, 'submit_otp', config.submit_otp,
      'papers', (select jsonb_agg(
      (select jsonb_agg(question->>'id' order by pos)
       from jsonb_array_elements(paper.value) with ordinality as q(question, pos)) order by paper.pos)
      from jsonb_array_elements(config.papers) with ordinality paper(value, pos)));
    when 'release' then
      if exists (select 1 from public.choice_attempts where quiz_id = p_quiz
        and submitted_at is null and clock_timestamp() <= deadline + interval '90 seconds') then
        raise exception 'An attempt is still within its submission window.';
      end if;
      update public.choice_papers set released_at = coalesce(released_at, clock_timestamp()) where quiz_id = p_quiz;
    when 'vote' then
      reaction := (p_payload->>'vote')::integer;
      if reaction is null or reaction not in (-1, 1) then raise exception 'Invalid vote.'; end if;
      insert into public.choice_teacher_votes (answer_id, vote)
      select c.id, reaction from public.choice_answers c
      join public.choice_attempts a on a.id = c.attempt_id
      where a.quiz_id = p_quiz and a.submitted_at is not null and c.id = (p_payload->>'answer_id')::uuid
      on conflict (answer_id) do update set vote = excluded.vote;
      if not found then raise exception 'Answer not found.'; end if;
    when 'mark' then
      update public.choice_answers c set teacher_mark = (p_payload->>'mark')::integer
      from public.choice_attempts a where c.attempt_id = a.id and a.quiz_id = p_quiz
        and a.submitted_at is not null and c.id = (p_payload->>'answer_id')::uuid;
      if not found then raise exception 'Answer not found.'; end if;
    when 'load' then null;
    else raise exception 'Unknown teacher action.';
  end case;

  select * into config from public.choice_papers where quiz_id = p_quiz;
  select s.review_at into review_at from public.choice_review_schedule s where s.quiz_id = p_quiz;
  return jsonb_build_object(
    'released_at', coalesce(config.released_at, case when review_at <= clock_timestamp() then review_at end),
    'review_opens_at', coalesce(config.released_at, review_at),
    'start_otp', config.start_otp, 'submit_otp', config.submit_otp,
    'attempts', coalesce((select jsonb_agg((to_jsonb(g) - 'admission') || jsonb_build_object('answers', coalesce((
      select jsonb_agg(to_jsonb(c) || jsonb_build_object('question', item.value->>'question_text',
        'solution', item.value->>'correct_option') order by item.pos)
      from public.choice_answer_counts c
      cross join lateral jsonb_array_elements(config.papers->g.paper) with ordinality item(value, pos)
      where c.attempt_id = g.id and c.question_id::text = item.value->>'id'), '[]'::jsonb)) order by g.submitted_at desc)
      from public.choice_grades g where g.quiz_id = p_quiz), '[]'::jsonb));
end;
$$;

revoke all on function public.choice_student_identity(text, text),
  public.choice_student_action(text, text, text, jsonb),
  public.choice_teacher_action(uuid, text, jsonb), public.save_choice_quiz(uuid, jsonb, jsonb)
  from public, anon, authenticated;
grant execute on function public.choice_student_identity(text, text),
  public.choice_student_action(text, text, text, jsonb) to anon, authenticated;
grant execute on function public.choice_teacher_action(uuid, text, jsonb),
  public.save_choice_quiz(uuid, jsonb, jsonb) to authenticated;

notify pgrst, 'reload schema';
commit;
