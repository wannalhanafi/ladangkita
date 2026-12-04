-- 13: keep the original file name of each photo / receipt so the app can show it, and let partners rename it.
alter table public.attachments add column if not exists file_name text;
alter table public.attachments drop constraint if exists attachments_file_name_len;
alter table public.attachments add constraint attachments_file_name_len check (file_name is null or char_length(file_name) between 1 and 200);
