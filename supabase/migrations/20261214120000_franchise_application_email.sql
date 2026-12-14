-- Заявка на франшизу с сайта: обязательная почта + откуда пришёл человек + защита от ботов.
--
-- Зачем (14.12.2026): из России пошли заявки, а WhatsApp там заблокирован — связаться можно
-- только по почте. Источник трафика неизвестен (на сайте нет аналитики) — сохраняем referrer/UTM.
--
--   franchise_applications.email        — почта (новая форма требует; старые/кэшированные
--                                          страницы без почты по-прежнему принимаются)
--   franchise_applications.source_meta  — {referrer, landing, utm_*, lang, tz, page}
--   submit_franchise_application(…, p_email, p_meta) — те же 5 параметров + 2 необязательных;
--     honeypot p_meta.hp ≠ '' → молча «ок» без записи; дубль за 24 ч — по телефону или почте.
--   franchise_application_on_insert — почта в событии и в алерте владельцу ({{4}} = источник · почта).

BEGIN;

ALTER TABLE public.franchise_applications
  ADD COLUMN IF NOT EXISTS email text,
  ADD COLUMN IF NOT EXISTS source_meta jsonb;

COMMENT ON COLUMN public.franchise_applications.email IS 'Почта заявителя (форма на сайте с 14.12.2026).';
COMMENT ON COLUMN public.franchise_applications.source_meta IS 'Откуда пришёл: referrer, первая страница входа, utm_*, язык, часовой пояс.';

-- Старая сигнатура из 5 параметров заменяется новой с 2 необязательными (иначе PostgREST
-- не сможет выбрать между перегрузками при вызове с 5 именованными параметрами).
DROP FUNCTION IF EXISTS public.submit_franchise_application(text, text, text, text, text);

CREATE FUNCTION public.submit_franchise_application(
  p_name text,
  p_phone text,
  p_city text,
  p_source text DEFAULT 'landing'::text,
  p_pd_consent_version text DEFAULT '2026-05-27-v1'::text,
  p_email text DEFAULT NULL,
  p_meta jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_existing_id uuid;
  v_new_id uuid;
  v_email text := NULLIF(lower(btrim(COALESCE(p_email, ''))), '');
  v_meta jsonb;
  v_key text;
BEGIN
  -- Honeypot: скрытое поле, которое человек не видит и не заполняет. Боту отвечаем «ок».
  IF NULLIF(btrim(COALESCE(p_meta ->> 'hp', '')), '') IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', false);
  END IF;

  -- Базовая валидация
  IF p_name IS NULL OR length(trim(p_name)) < 1 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'name_required');
  END IF;
  IF p_phone IS NULL OR length(regexp_replace(p_phone, '[^+\d]', '', 'g')) < 10 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'phone_invalid');
  END IF;
  IF v_email IS NOT NULL AND (length(v_email) > 254 OR v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]{2,}$') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'email_invalid');
  END IF;
  IF p_pd_consent_version IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'consent_required');
  END IF;

  -- Источник: только известные ключи, строки не длиннее 500 символов.
  IF jsonb_typeof(p_meta) = 'object' THEN
    v_meta := '{}'::jsonb;
    FOREACH v_key IN ARRAY ARRAY['referrer', 'landing', 'page', 'utm_source', 'utm_medium',
                                 'utm_campaign', 'utm_content', 'utm_term', 'lang', 'tz'] LOOP
      IF NULLIF(btrim(COALESCE(p_meta ->> v_key, '')), '') IS NOT NULL THEN
        v_meta := v_meta || jsonb_build_object(v_key, left(btrim(p_meta ->> v_key), 500));
      END IF;
    END LOOP;
    IF v_meta = '{}'::jsonb THEN v_meta := NULL; END IF;
  END IF;

  -- Dedup: заявка с этим телефоном или почтой за последние 24 часа
  SELECT id INTO v_existing_id
  FROM franchise_applications
  WHERE created_at > now() - interval '24 hours'
    AND (phone = p_phone OR (v_email IS NOT NULL AND email = v_email))
  ORDER BY created_at DESC
  LIMIT 1;

  IF v_existing_id IS NOT NULL THEN
    -- Дубль — дописываем почту, если её не было, и возвращаем успех без новой записи
    IF v_email IS NOT NULL THEN
      UPDATE franchise_applications SET email = v_email, updated_at = now()
      WHERE id = v_existing_id AND email IS NULL;
    END IF;
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'id', v_existing_id);
  END IF;

  -- Создаём новую заявку (триггер сработает автоматически)
  INSERT INTO franchise_applications(
    name, phone, email, city, source, source_meta,
    pd_consent_at, pd_consent_version, last_activity_at
  ) VALUES (
    trim(p_name), p_phone, v_email, NULLIF(trim(p_city), ''), p_source, v_meta,
    now(), p_pd_consent_version, now()
  )
  RETURNING id INTO v_new_id;

  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'id', v_new_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_franchise_application(text, text, text, text, text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_franchise_application(text, text, text, text, text, text, jsonb)
  TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.franchise_application_on_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_crm_url text;
  v_owner_phone text;
BEGIN
  -- Читаем конфиг
  SELECT value INTO v_crm_url FROM franchise_config WHERE key = 'crm_base_url';
  SELECT value INTO v_owner_phone FROM franchise_config WHERE key = 'owner_whatsapp';

  -- 1. Timeline event: заявка получена
  INSERT INTO franchise_application_events(application_id, event_type, payload, note)
  VALUES (
    NEW.id,
    'application_received',
    jsonb_build_object(
      'source', NEW.source,
      'name', NEW.name,
      'phone', NEW.phone,
      'email', NEW.email,
      'city', NEW.city,
      'source_meta', NEW.source_meta,
      'pd_consent_at', NEW.pd_consent_at
    ),
    'Заявка получена от ' || NEW.name || ' (' || NEW.phone || COALESCE(', ' || NEW.email, '') || ')'
  );

  -- 2. Welcome лиду УБРАН из автоочереди.
  --    Шлётся руками владельцем через wa.me-кнопку «Отправить welcome» в карточке лида (CRM),
  --    чтобы сообщение шло с личного +996 555, а не с розничного +996 705 (Cloud API).
  --    Эндпоинт регистрирует событие welcome_sent_manually и переводит статус confirmed → contacted.

  -- 3. Alert владельцу (всегда — независимо от согласия). В шаблоне 5 переменных,
  --    почту добавляем к источнику: «landing · name@mail.ru».
  INSERT INTO franchise_whatsapp_outbox(
    application_id, recipient_role, phone_number,
    template_name, template_language, template_variables
  ) VALUES (
    NEW.id, 'owner', v_owner_phone,
    'franchise_alert_ru', 'ru',
    jsonb_build_object(
      '1', NEW.name,
      '2', NEW.phone,
      '3', COALESCE(NEW.city, 'не указан'),
      '4', COALESCE(NEW.source, 'unknown') || COALESCE(' · ' || NEW.email, ''),
      '5', v_crm_url || '/admin/franchise-applications/' || NEW.id::text
    )
  );

  INSERT INTO franchise_application_events(application_id, event_type, note)
  VALUES (NEW.id, 'owner_alert_queued', 'Alert владельцу поставлен в очередь');

  RETURN NEW;
END;
$function$;

COMMIT;
