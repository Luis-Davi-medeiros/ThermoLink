-- ==============================================================================
-- THERMOLINK - BLOQUEIO EFETIVO NA ÁREA DO USUÁRIO (BANCO, API/RLS & REALTIME)
-- ==============================================================================
-- Objetivo:
--   Quando o administrador bloquear uma cerâmica (status = 'Bloqueado'):
--   1. Impedir consultas diretas à API (PostgREST/Supabase) para leituras,
--      fornos, dispositivos, notificações e histórico da cerâmica bloqueada.
--   2. Impedir operações de escrita e alteração de dados (setpoints, fornos,
--      cerâmicas, dispositivos, contatos) por usuários bloqueados ou não-admin.
--   3. Manter a coleta de telemetria dos dispositivos ESP8266 funcionando
--      normalmente em segundo plano (INSERT em leituras via trigger SECURITY DEFINER).
--   4. Manter acesso total do Master Admin via token de sessão validado no banco
--      (public.admin_sessions + cabeçalho x-thermolink-admin-token).
--   5. Habilitar Supabase Realtime na tabela public.ceramicas para revogação
--      imediata de sessões abertas assim que o bloqueio ocorrer.
-- ==============================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- 1. Garante colunas auxiliares de controle de bloqueio em public.ceramicas
ALTER TABLE public.ceramicas ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'Ativo';
ALTER TABLE public.ceramicas ADD COLUMN IF NOT EXISTS motivo_bloqueio TEXT;
ALTER TABLE public.ceramicas ADD COLUMN IF NOT EXISTS bloqueado_em TIMESTAMPTZ;
ALTER TABLE public.ceramicas ADD COLUMN IF NOT EXISTS total_acessos INT DEFAULT 0;

CREATE INDEX IF NOT EXISTS idx_ceramicas_status ON public.ceramicas(status);

-- Garante Realtime com payload completo (status e motivo_bloqueio) em UPDATE
ALTER TABLE public.ceramicas REPLICA IDENTITY FULL;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
        IF NOT EXISTS (
            SELECT 1
            FROM pg_publication_tables
            WHERE pubname = 'supabase_realtime'
              AND schemaname = 'public'
              AND tablename = 'ceramicas'
        ) THEN
            ALTER PUBLICATION supabase_realtime ADD TABLE public.ceramicas;
        END IF;
    END IF;
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Aviso ao adicionar ceramicas ao supabase_realtime: %', SQLERRM;
END $$;

-- ==============================================================================
-- 2. SESSÕES ADMINISTRATIVAS NO BANCO (IMPOSSÍVEL FORJAR PELO CLIENTE)
-- ==============================================================================
CREATE TABLE IF NOT EXISTS public.admin_sessions (
    token       TEXT PRIMARY KEY,
    username    TEXT NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    expires_at  TIMESTAMPTZ NOT NULL DEFAULT (NOW() + INTERVAL '24 hours')
);

ALTER TABLE public.admin_sessions ENABLE ROW LEVEL SECURITY;

-- Nenhuma role anon/authenticated pode ler ou manipular admin_sessions diretamente
DROP POLICY IF EXISTS "deny_all_admin_sessions" ON public.admin_sessions;
CREATE POLICY "deny_all_admin_sessions"
ON public.admin_sessions
FOR ALL
USING (auth.role() = 'service_role')
WITH CHECK (auth.role() = 'service_role');

-- Tabela de credenciais administrativas (hash bcrypt/sha256)
CREATE TABLE IF NOT EXISTS public.admin_credentials (
    username        TEXT PRIMARY KEY,
    password_hash   TEXT NOT NULL,
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.admin_credentials ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "deny_all_admin_credentials" ON public.admin_credentials;
CREATE POLICY "deny_all_admin_credentials"
ON public.admin_credentials
FOR ALL
USING (auth.role() = 'service_role')
WITH CHECK (auth.role() = 'service_role');

-- Seed inicial do Master Admin (compatível com pgcrypto em 'extensions' ou 'public')
DO $$
BEGIN
    PERFORM set_config('search_path', 'public, extensions', true);
    INSERT INTO public.admin_credentials (username, password_hash)
    VALUES ('admin', crypt('thermolink2026', gen_salt('bf', 10)))
    ON CONFLICT (username) DO NOTHING;
END $$;

-- Função RPC de login do Master Admin (gera token criptográfico de 256 bits)
CREATE OR REPLACE FUNCTION public.fn_admin_login(
    p_username TEXT,
    p_senha    TEXT
)
RETURNS TABLE (
    ok          BOOLEAN,
    token       TEXT,
    expires_at  TIMESTAMPTZ
)
SECURITY DEFINER
SET search_path = public, extensions
LANGUAGE plpgsql AS $$
DECLARE
    v_valid     BOOLEAN := FALSE;
    v_token     TEXT;
    v_expires   TIMESTAMPTZ := NOW() + INTERVAL '24 hours';
BEGIN
    SELECT EXISTS (
        SELECT 1
        FROM public.admin_credentials ac
        WHERE LOWER(ac.username) = LOWER(TRIM(p_username))
          AND ac.password_hash = crypt(p_senha, ac.password_hash)
    ) INTO v_valid;

    IF NOT v_valid THEN
        RETURN QUERY SELECT FALSE, NULL::TEXT, NULL::TIMESTAMPTZ;
        RETURN;
    END IF;

    -- Remove sessões expiradas
    DELETE FROM public.admin_sessions WHERE public.admin_sessions.expires_at < NOW();

    v_token := encode(gen_random_bytes(32), 'hex');

    INSERT INTO public.admin_sessions (token, username, expires_at)
    VALUES (v_token, LOWER(TRIM(p_username)), v_expires);

    RETURN QUERY SELECT TRUE, v_token, v_expires;
END;
$$;

-- Função RPC explícita para o Master Admin bloquear ou liberar uma cerâmica
-- (Nunca falha silenciosamente com 0 linhas: exige sessão admin válida e retorna o registro atualizado)
CREATE OR REPLACE FUNCTION public.fn_admin_alterar_status_ceramica(
    p_ceramica_id TEXT,
    p_status      TEXT,
    p_motivo      TEXT DEFAULT NULL
)
RETURNS TABLE (
    id              TEXT,
    nome            TEXT,
    status          TEXT,
    motivo_bloqueio TEXT,
    bloqueado_em    TIMESTAMPTZ
)
SECURITY DEFINER
SET search_path = public, extensions
LANGUAGE plpgsql AS $$
DECLARE
    v_status TEXT := CASE
        WHEN LOWER(TRIM(COALESCE(p_status, ''))) IN ('bloqueado', 'suspenso', 'inativo', 'desativado') THEN 'Bloqueado'
        ELSE 'Ativo'
    END;
BEGIN
    IF NOT public.fn_is_master_admin() THEN
        RAISE EXCEPTION 'Sessão administrativa expirada ou não autenticada. Faça login novamente no Painel Master.'
            USING ERRCODE = '42501';
    END IF;

    IF p_ceramica_id IS NULL OR TRIM(p_ceramica_id) = '' THEN
        RAISE EXCEPTION 'ID da cerâmica inválido.';
    END IF;

    RETURN QUERY
    UPDATE public.ceramicas c
    SET status = v_status,
        motivo_bloqueio = CASE WHEN v_status = 'Bloqueado' THEN p_motivo ELSE NULL END,
        bloqueado_em = CASE WHEN v_status = 'Bloqueado' THEN NOW() ELSE NULL END,
        updated_at = NOW()
    WHERE c.id = TRIM(p_ceramica_id)
    RETURNING c.id, c.nome, c.status, c.motivo_bloqueio, c.bloqueado_em;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cerâmica "%" não encontrada no banco de dados.', p_ceramica_id;
    END IF;
END;
$$;

-- Função RPC de logout do Master Admin (revoga o token imediatamente)
CREATE OR REPLACE FUNCTION public.fn_admin_logout(p_token TEXT)
RETURNS BOOLEAN
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql AS $$
BEGIN
    IF p_token IS NULL OR TRIM(p_token) = '' THEN
        RETURN FALSE;
    END IF;
    DELETE FROM public.admin_sessions WHERE token = p_token;
    RETURN TRUE;
END;
$$;

-- Verifica se a requisição atual possui privilégio de Master Admin ou service_role
CREATE OR REPLACE FUNCTION public.fn_is_master_admin()
RETURNS BOOLEAN
SECURITY DEFINER
STABLE
SET search_path = public
LANGUAGE plpgsql AS $$
DECLARE
    v_headers JSON;
    v_token   TEXT;
BEGIN
    IF auth.role() = 'service_role' THEN
        RETURN TRUE;
    END IF;

    BEGIN
        v_headers := current_setting('request.headers', true)::json;
        v_token := v_headers ->> 'x-thermolink-admin-token';
    EXCEPTION WHEN OTHERS THEN
        v_token := NULL;
    END;

    IF v_token IS NULL OR LENGTH(v_token) < 32 THEN
        RETURN FALSE;
    END IF;

    RETURN EXISTS (
        SELECT 1
        FROM public.admin_sessions s
        WHERE s.token = v_token
          AND s.expires_at > NOW()
    );
END;
$$;

-- ==============================================================================
-- 3. FUNÇÕES AUXILIARES DE VERIFICAÇÃO DE BLOQUEIO DA CERÂMICA
-- ==============================================================================

-- Retorna TRUE apenas se a cerâmica existir e NÃO estiver bloqueada/suspensa/desativada
CREATE OR REPLACE FUNCTION public.fn_ceramica_esta_ativa(p_ceramica_id TEXT)
RETURNS BOOLEAN
SECURITY DEFINER
STABLE
SET search_path = public
LANGUAGE plpgsql AS $$
DECLARE
    v_status TEXT;
BEGIN
    IF p_ceramica_id IS NULL OR TRIM(p_ceramica_id) = '' THEN
        RETURN FALSE;
    END IF;

    SELECT c.status
    INTO v_status
    FROM public.ceramicas c
    WHERE c.id = p_ceramica_id
    LIMIT 1;

    IF v_status IS NULL THEN
        RETURN FALSE;
    END IF;

    RETURN LOWER(TRIM(v_status)) NOT IN ('bloqueado', 'suspenso', 'inativo', 'desativado');
END;
$$;

-- Verifica se um dispositivo (por ID ou serial) pertence a uma cerâmica ativa
-- (Se o dispositivo pertence a uma cerâmica bloqueada, retorna FALSE!)
CREATE OR REPLACE FUNCTION public.fn_dispositivo_ceramica_ativa(
    p_dispositivo_id BIGINT,
    p_numero_serie   TEXT
)
RETURNS BOOLEAN
SECURITY DEFINER
STABLE
SET search_path = public
LANGUAGE plpgsql AS $$
DECLARE
    v_cid TEXT;
BEGIN
    SELECT d.ceramica_id
    INTO v_cid
    FROM public.dispositivos d
    WHERE (p_dispositivo_id IS NOT NULL AND d.id = p_dispositivo_id)
       OR (p_numero_serie IS NOT NULL AND (d.numero_serie = p_numero_serie OR d.serial = p_numero_serie))
    LIMIT 1;

    -- Dispositivo não vinculado a nenhuma cerâmica não pertence a cerâmica bloqueada
    IF v_cid IS NULL THEN
        RETURN TRUE;
    END IF;

    RETURN public.fn_ceramica_esta_ativa(v_cid);
END;
$$;

-- RPC segura para o app do usuário consultar apenas o status atual da própria cerâmica
CREATE OR REPLACE FUNCTION public.fn_verificar_status_ceramica(
    p_ceramica_id TEXT DEFAULT NULL,
    p_username    TEXT DEFAULT NULL
)
RETURNS TABLE (
    id              TEXT,
    nome            TEXT,
    status          TEXT,
    motivo_bloqueio TEXT,
    bloqueado_em    TIMESTAMPTZ
)
SECURITY DEFINER
STABLE
SET search_path = public
LANGUAGE plpgsql AS $$
BEGIN
    IF p_ceramica_id IS NOT NULL AND TRIM(p_ceramica_id) <> '' THEN
        RETURN QUERY
        SELECT c.id, c.nome, c.status, c.motivo_bloqueio, c.bloqueado_em
        FROM public.ceramicas c
        WHERE c.id = TRIM(p_ceramica_id)
        LIMIT 1;
        IF FOUND THEN
            RETURN;
        END IF;
    END IF;

    IF p_username IS NOT NULL AND TRIM(p_username) <> '' THEN
        RETURN QUERY
        SELECT c.id, c.nome, c.status, c.motivo_bloqueio, c.bloqueado_em
        FROM public.ceramicas c
        WHERE LOWER(c.username) = LOWER(TRIM(p_username))
        LIMIT 1;
    END IF;
END;
$$;

-- RPC segura para registrar último acesso sem expor UPDATE livre em public.ceramicas
CREATE OR REPLACE FUNCTION public.fn_registrar_ultimo_acesso_ceramica(
    p_ceramica_id   TEXT,
    p_total_acessos INT DEFAULT NULL
)
RETURNS BOOLEAN
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql AS $$
BEGIN
    IF p_ceramica_id IS NULL OR TRIM(p_ceramica_id) = '' THEN
        RETURN FALSE;
    END IF;

    -- Só atualiza telemetria de acesso se a cerâmica estiver ativa
    IF NOT public.fn_ceramica_esta_ativa(p_ceramica_id) THEN
        RETURN FALSE;
    END IF;

    UPDATE public.ceramicas
    SET ultimo_acesso = NOW(),
        total_acessos = COALESCE(p_total_acessos, total_acessos)
    WHERE id = p_ceramica_id;

    RETURN FOUND;
END;
$$;

-- Atualiza fn_processar_nova_leitura como SECURITY DEFINER para que o ESP8266
-- continue gravando leituras e atualizando ultimo_acesso mesmo quando o cliente estiver bloqueado
CREATE OR REPLACE FUNCTION public.fn_processar_nova_leitura()
RETURNS TRIGGER
SECURITY DEFINER
SET search_path = public
LANGUAGE plpgsql AS $$
DECLARE
    v_ceramica_id TEXT;
    v_serial      TEXT;
    v_disp_id     INT;
BEGIN
    IF NEW.created_at IS NULL THEN
        NEW.created_at := NOW();
    END IF;
    IF NEW.data_hora IS NULL THEN
        NEW.data_hora := NEW.created_at;
    END IF;

    IF NEW.forno_id IS NULL OR NEW.forno_id = 0 THEN
        NEW.forno_id := NEW.modulo_alutal;
    END IF;

    SELECT d.ceramica_id, COALESCE(d.numero_serie, d.serial), d.id
    INTO v_ceramica_id, v_serial, v_disp_id
    FROM public.dispositivos d
    WHERE (NEW.dispositivo_id IS NOT NULL AND d.id = NEW.dispositivo_id)
       OR (NEW.numero_serie IS NOT NULL AND (d.numero_serie = NEW.numero_serie OR d.serial = NEW.numero_serie))
    LIMIT 1;

    IF v_ceramica_id IS NOT NULL THEN
        NEW.ceramica_id := v_ceramica_id;
    END IF;

    IF (NEW.numero_serie IS NULL OR NEW.numero_serie = '') AND v_serial IS NOT NULL THEN
        NEW.numero_serie := v_serial;
    END IF;

    IF (NEW.dispositivo_id IS NULL OR NEW.dispositivo_id = 0) AND v_disp_id IS NOT NULL THEN
        NEW.dispositivo_id := v_disp_id;
    END IF;

    IF v_disp_id IS NOT NULL OR NEW.numero_serie IS NOT NULL THEN
        UPDATE public.dispositivos
        SET ultimo_acesso = NEW.created_at,
            status = CASE WHEN ceramica_id IS NOT NULL THEN 'Vinculado' ELSE status END
        WHERE id = v_disp_id
           OR numero_serie = NEW.numero_serie
           OR serial = NEW.numero_serie;
    END IF;

    RETURN NEW;
END;
$$;

-- ==============================================================================
-- 4. REVOGAÇÃO DE POLÍTICAS PERMISSIVAS & APLICAÇÃO DE RLS COM BLOQUEIO EFETIVO
-- ==============================================================================
DO $$
DECLARE
    pol RECORD;
BEGIN
    FOR pol IN
        SELECT tablename, policyname
        FROM pg_policies
        WHERE schemaname = 'public'
          AND tablename IN (
              'ceramicas', 'dispositivos', 'fornos', 'leituras',
              'ceramica_contatos', 'whatsapp_config', 'whatsapp_logs',
              'notificacoes', 'acessos_usuarios'
          )
    LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', pol.policyname, pol.tablename);
    END LOOP;
END $$;

-- ------------------------------------------------------------------------------
-- A. CERAMICAS: leitura segura (para status/Realtime); escrita SOMENTE Admin
-- (Impede que usuário bloqueado execute UPDATE ceramicas SET status = 'Ativo')
-- ------------------------------------------------------------------------------
ALTER TABLE public.ceramicas ENABLE ROW LEVEL SECURITY;

CREATE POLICY "rls_ceramicas_select_status"
ON public.ceramicas
FOR SELECT
USING (true);

CREATE POLICY "rls_ceramicas_insert_admin"
ON public.ceramicas
FOR INSERT
WITH CHECK (public.fn_is_master_admin());

CREATE POLICY "rls_ceramicas_update_admin"
ON public.ceramicas
FOR UPDATE
USING (public.fn_is_master_admin())
WITH CHECK (public.fn_is_master_admin());

CREATE POLICY "rls_ceramicas_delete_admin"
ON public.ceramicas
FOR DELETE
USING (public.fn_is_master_admin());

-- ------------------------------------------------------------------------------
-- B. LEITURAS: BLOQUEIA consultas diretas à API para cerâmicas bloqueadas!
-- ESP8266 continua inserindo leituras normalmente (INSERT liberado).
-- ------------------------------------------------------------------------------
ALTER TABLE public.leituras ENABLE ROW LEVEL SECURITY;

CREATE POLICY "rls_leituras_insert_esp"
ON public.leituras
FOR INSERT
WITH CHECK (true);

CREATE POLICY "rls_leituras_select_active_only"
ON public.leituras
FOR SELECT
USING (
    public.fn_is_master_admin()
    OR (
        (ceramica_id IS NULL OR public.fn_ceramica_esta_ativa(ceramica_id))
        AND public.fn_dispositivo_ceramica_ativa(dispositivo_id, numero_serie)
        AND (ceramica_id IS NOT NULL OR dispositivo_id IS NOT NULL OR numero_serie IS NOT NULL)
    )
);

CREATE POLICY "rls_leituras_update_admin"
ON public.leituras
FOR UPDATE
USING (public.fn_is_master_admin())
WITH CHECK (public.fn_is_master_admin());

CREATE POLICY "rls_leituras_delete_admin"
ON public.leituras
FOR DELETE
USING (public.fn_is_master_admin());

-- ------------------------------------------------------------------------------
-- C. FORNOS (inclui Setpoints RS485): BLOQUEIA leitura e escrita para bloqueados!
-- ------------------------------------------------------------------------------
ALTER TABLE public.fornos ENABLE ROW LEVEL SECURITY;

CREATE POLICY "rls_fornos_select_active_only"
ON public.fornos
FOR SELECT
USING (
    public.fn_is_master_admin()
    OR public.fn_ceramica_esta_ativa(ceramica_id)
);

CREATE POLICY "rls_fornos_insert_active_only"
ON public.fornos
FOR INSERT
WITH CHECK (
    public.fn_is_master_admin()
    OR public.fn_ceramica_esta_ativa(ceramica_id)
);

CREATE POLICY "rls_fornos_update_active_only"
ON public.fornos
FOR UPDATE
USING (
    public.fn_is_master_admin()
    OR public.fn_ceramica_esta_ativa(ceramica_id)
)
WITH CHECK (
    public.fn_is_master_admin()
    OR public.fn_ceramica_esta_ativa(ceramica_id)
);

CREATE POLICY "rls_fornos_delete_admin"
ON public.fornos
FOR DELETE
USING (public.fn_is_master_admin());

-- ------------------------------------------------------------------------------
-- D. DISPOSITIVOS: BLOQUEIA consulta e edição de dispositivos de cerâmica bloqueada!
-- ------------------------------------------------------------------------------
ALTER TABLE public.dispositivos ENABLE ROW LEVEL SECURITY;

CREATE POLICY "rls_dispositivos_select_active_only"
ON public.dispositivos
FOR SELECT
USING (
    public.fn_is_master_admin()
    OR ceramica_id IS NULL
    OR public.fn_ceramica_esta_ativa(ceramica_id)
);

CREATE POLICY "rls_dispositivos_insert_admin"
ON public.dispositivos
FOR INSERT
WITH CHECK (public.fn_is_master_admin());

CREATE POLICY "rls_dispositivos_update_admin_or_esp_active"
ON public.dispositivos
FOR UPDATE
USING (
    public.fn_is_master_admin()
    OR ceramica_id IS NULL
    OR public.fn_ceramica_esta_ativa(ceramica_id)
)
WITH CHECK (
    public.fn_is_master_admin()
    OR ceramica_id IS NULL
    OR public.fn_ceramica_esta_ativa(ceramica_id)
);

CREATE POLICY "rls_dispositivos_delete_admin"
ON public.dispositivos
FOR DELETE
USING (public.fn_is_master_admin());

-- ------------------------------------------------------------------------------
-- E. CONTATOS, WHATSAPP CONFIG & LOGS: EXCLUSIVO DO ADMIN
-- ------------------------------------------------------------------------------
ALTER TABLE public.ceramica_contatos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.whatsapp_config   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.whatsapp_logs     ENABLE ROW LEVEL SECURITY;

CREATE POLICY "rls_contatos_admin_only"
ON public.ceramica_contatos
FOR ALL
USING (public.fn_is_master_admin())
WITH CHECK (public.fn_is_master_admin());

CREATE POLICY "rls_whatsapp_config_admin_only"
ON public.whatsapp_config
FOR ALL
USING (public.fn_is_master_admin())
WITH CHECK (public.fn_is_master_admin());

CREATE POLICY "rls_whatsapp_logs_admin_only"
ON public.whatsapp_logs
FOR ALL
USING (public.fn_is_master_admin())
WITH CHECK (public.fn_is_master_admin());

-- ------------------------------------------------------------------------------
-- F. NOTIFICAÇÕES & ACESSOS_USUARIOS (se existirem no banco)
-- ------------------------------------------------------------------------------
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'notificacoes') THEN
        EXECUTE 'ALTER TABLE public.notificacoes ENABLE ROW LEVEL SECURITY';
        EXECUTE $pol$
            CREATE POLICY "rls_notificacoes_select_active_only"
            ON public.notificacoes
            FOR SELECT
            USING (
                public.fn_is_master_admin()
                OR empresa IS NULL
                OR NOT EXISTS (
                    SELECT 1 FROM public.ceramicas c
                    WHERE (LOWER(c.nome) = LOWER(notificacoes.empresa) OR LOWER(c.username) = LOWER(notificacoes.empresa))
                      AND LOWER(TRIM(COALESCE(c.status, 'Ativo'))) IN ('bloqueado', 'suspenso', 'inativo', 'desativado')
                )
            )
        $pol$;
        EXECUTE $pol$
            CREATE POLICY "rls_notificacoes_modify_admin"
            ON public.notificacoes
            FOR ALL
            USING (public.fn_is_master_admin())
            WITH CHECK (public.fn_is_master_admin())
        $pol$;
    END IF;

    IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'acessos_usuarios') THEN
        EXECUTE 'ALTER TABLE public.acessos_usuarios ENABLE ROW LEVEL SECURITY';
        EXECUTE $pol$
            CREATE POLICY "rls_acessos_select_admin"
            ON public.acessos_usuarios
            FOR SELECT
            USING (public.fn_is_master_admin())
        $pol$;
        EXECUTE $pol$
            CREATE POLICY "rls_acessos_insert_active"
            ON public.acessos_usuarios
            FOR INSERT
            WITH CHECK (
                public.fn_is_master_admin()
                OR ceramica_id IS NULL
                OR public.fn_ceramica_esta_ativa(ceramica_id)
            )
        $pol$;
        EXECUTE $pol$
            CREATE POLICY "rls_acessos_update_active"
            ON public.acessos_usuarios
            FOR UPDATE
            USING (
                public.fn_is_master_admin()
                OR ceramica_id IS NULL
                OR public.fn_ceramica_esta_ativa(ceramica_id)
            )
            WITH CHECK (
                public.fn_is_master_admin()
                OR ceramica_id IS NULL
                OR public.fn_ceramica_esta_ativa(ceramica_id)
            )
        $pol$;
    END IF;
END $$;

-- ==============================================================================
-- 5. RETENÇÃO & LIMPEZA DE LEITURAS ANTIGAS (EVITA ENCHER O BANCO DE DADOS)
-- ==============================================================================

CREATE TABLE IF NOT EXISTS public.retencao_config (
    id                    TEXT PRIMARY KEY DEFAULT 'config_retencao',
    meses_retencao        INT NOT NULL DEFAULT 2,
    limpeza_automatica    BOOLEAN NOT NULL DEFAULT true,
    ultima_limpeza_em     TIMESTAMPTZ,
    ultimo_total_excluido BIGINT NOT NULL DEFAULT 0,
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.retencao_config ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "rls_retencao_config_admin_only" ON public.retencao_config;
CREATE POLICY "rls_retencao_config_admin_only"
ON public.retencao_config
FOR ALL
USING (public.fn_is_master_admin())
WITH CHECK (public.fn_is_master_admin());

INSERT INTO public.retencao_config (id, meses_retencao, limpeza_automatica)
VALUES ('config_retencao', 2, true)
ON CONFLICT (id) DO NOTHING;

-- Garante índice B-Tree em created_at para consultas e exclusões ultrarrápidas sem timeout
CREATE INDEX IF NOT EXISTS idx_leituras_created_at_desc ON public.leituras(created_at DESC);

-- Função interna para limpeza automática (pode ser chamada pelo pg_cron diariamente)
CREATE OR REPLACE FUNCTION public.fn_limpar_leituras_antigas_auto()
RETURNS BIGINT
SECURITY DEFINER
SET search_path = public, extensions
LANGUAGE plpgsql AS $$
DECLARE
    v_meses        INT := 2;
    v_auto         BOOLEAN := TRUE;
    v_cutoff       TIMESTAMPTZ;
    v_lote         BIGINT := 0;
    v_total_apag   BIGINT := 0;
BEGIN
    PERFORM set_config('statement_timeout', '120000', true);

    SELECT meses_retencao, limpeza_automatica
    INTO v_meses, v_auto
    FROM public.retencao_config
    WHERE id = 'config_retencao'
    LIMIT 1;

    IF NOT COALESCE(v_auto, TRUE) THEN
        RETURN 0;
    END IF;

    v_meses := GREATEST(1, LEAST(36, COALESCE(v_meses, 2)));
    v_cutoff := NOW() - make_interval(months => v_meses);

    -- Remove em lotes indexados de 5.000 linhas para evitar travamentos ou timeout
    LOOP
        WITH alvo AS (
            SELECT l.id
            FROM public.leituras l
            WHERE l.created_at < v_cutoff
            ORDER BY l.created_at ASC
            LIMIT 5000
        )
        DELETE FROM public.leituras l
        USING alvo a
        WHERE l.id = a.id;

        GET DIAGNOSTICS v_lote = ROW_COUNT;
        v_total_apag := v_total_apag + v_lote;
        EXIT WHEN v_lote < 5000;
    END LOOP;

    UPDATE public.retencao_config
    SET ultima_limpeza_em = NOW(),
        ultimo_total_excluido = v_total_apag,
        updated_at = NOW()
    WHERE id = 'config_retencao';

    RETURN v_total_apag;
END;
$$;

-- Consulta estatísticas de espaço e quantas leituras serão removidas (otimizada com índices)
CREATE OR REPLACE FUNCTION public.fn_admin_estatisticas_retencao(
    p_meses INT DEFAULT NULL
)
RETURNS TABLE (
    meses_configurados      INT,
    meses_simulados         INT,
    limpeza_automatica      BOOLEAN,
    ultima_limpeza_em       TIMESTAMPTZ,
    ultimo_total_excluido   BIGINT,
    total_leituras          BIGINT,
    leituras_a_excluir      BIGINT,
    leitura_mais_antiga     TIMESTAMPTZ,
    leitura_mais_recente    TIMESTAMPTZ,
    data_corte              TIMESTAMPTZ,
    tamanho_tabela_leituras TEXT
)
SECURITY DEFINER
SET search_path = public, extensions
LANGUAGE plpgsql AS $$
DECLARE
    v_cfg_meses INT := 2;
    v_sim_meses INT := 2;
    v_auto      BOOLEAN := TRUE;
    v_ult_em    TIMESTAMPTZ;
    v_ult_tot   BIGINT := 0;
    v_cutoff    TIMESTAMPTZ;
    v_tot       BIGINT := 0;
    v_excluir   BIGINT := 0;
    v_min_dt    TIMESTAMPTZ;
    v_max_dt    TIMESTAMPTZ;
BEGIN
    IF NOT public.fn_is_master_admin() THEN
        RAISE EXCEPTION 'Sessão administrativa não autenticada.' USING ERRCODE = '42501';
    END IF;

    -- Estende timeout local para suportar tabelas grandes sem cancelar consulta
    PERFORM set_config('statement_timeout', '25000', true);

    SELECT rc.meses_retencao, rc.limpeza_automatica, rc.ultima_limpeza_em, rc.ultimo_total_excluido
    INTO v_cfg_meses, v_auto, v_ult_em, v_ult_tot
    FROM public.retencao_config rc
    WHERE rc.id = 'config_retencao'
    LIMIT 1;

    v_cfg_meses := GREATEST(1, LEAST(36, COALESCE(v_cfg_meses, 2)));
    v_sim_meses := GREATEST(1, LEAST(36, COALESCE(p_meses, v_cfg_meses)));
    v_cutoff := NOW() - make_interval(months => v_sim_meses);

    -- Consultas indexadas instantâneas (< 1ms) para data mais antiga e mais recente
    SELECT l.created_at INTO v_min_dt
    FROM public.leituras l
    WHERE l.created_at IS NOT NULL
    ORDER BY l.created_at ASC
    LIMIT 1;

    SELECT l.created_at INTO v_max_dt
    FROM public.leituras l
    WHERE l.created_at IS NOT NULL
    ORDER BY l.created_at DESC
    LIMIT 1;

    -- Estimativa ultrarrápida do catálogo do PostgreSQL (evita full scan em tabelas gigantes)
    SELECT GREATEST(0, COALESCE(c.reltuples::BIGINT, 0))
    INTO v_tot
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'leituras';

    IF v_tot = 0 AND v_max_dt IS NOT NULL THEN
        SELECT COUNT(*) INTO v_tot FROM public.leituras;
    END IF;

    -- Contagem indexada direta em created_at (sem COALESCE para usar idx_leituras_created_at_desc)
    IF v_min_dt IS NOT NULL AND v_min_dt < v_cutoff THEN
        SELECT COUNT(*)
        INTO v_excluir
        FROM public.leituras l
        WHERE l.created_at < v_cutoff;
    ELSE
        v_excluir := 0;
    END IF;

    RETURN QUERY SELECT
        v_cfg_meses,
        v_sim_meses,
        COALESCE(v_auto, TRUE),
        v_ult_em,
        COALESCE(v_ult_tot, 0),
        COALESCE(v_tot, 0),
        COALESCE(v_excluir, 0),
        v_min_dt,
        v_max_dt,
        v_cutoff,
        pg_size_pretty(pg_total_relation_size('public.leituras'));
END;
$$;

-- Salva política de retenção escolhida no painel admin (ex: 1, 2, 3, 6 ou 12 meses)
CREATE OR REPLACE FUNCTION public.fn_admin_salvar_config_retencao(
    p_meses INT,
    p_auto  BOOLEAN DEFAULT TRUE
)
RETURNS TABLE (
    meses_retencao     INT,
    limpeza_automatica BOOLEAN,
    updated_at         TIMESTAMPTZ
)
SECURITY DEFINER
SET search_path = public, extensions
LANGUAGE plpgsql AS $$
DECLARE
    v_meses INT := GREATEST(1, LEAST(36, COALESCE(p_meses, 2)));
BEGIN
    IF NOT public.fn_is_master_admin() THEN
        RAISE EXCEPTION 'Sessão administrativa não autenticada.' USING ERRCODE = '42501';
    END IF;

    INSERT INTO public.retencao_config (id, meses_retencao, limpeza_automatica, updated_at)
    VALUES ('config_retencao', v_meses, COALESCE(p_auto, TRUE), NOW())
    ON CONFLICT (id) DO UPDATE
    SET meses_retencao = EXCLUDED.meses_retencao,
        limpeza_automatica = EXCLUDED.limpeza_automatica,
        updated_at = NOW();

    -- Agenda/atualiza rotina automática diária se a extensão pg_cron estiver disponível
    BEGIN
        IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
            PERFORM cron.unschedule('thermolink_limpeza_leituras_diaria')
            WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'thermolink_limpeza_leituras_diaria');

            IF COALESCE(p_auto, TRUE) THEN
                PERFORM cron.schedule(
                    'thermolink_limpeza_leituras_diaria',
                    '0 3 * * *',
                    'SELECT public.fn_limpar_leituras_antigas_auto();'
                );
            END IF;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        NULL;
    END;

    RETURN QUERY
    SELECT rc.meses_retencao, rc.limpeza_automatica, rc.updated_at
    FROM public.retencao_config rc
    WHERE rc.id = 'config_retencao';
END;
$$;

-- Executa a exclusão em lote seguro e indexado das leituras mais antigas que p_meses
CREATE OR REPLACE FUNCTION public.fn_admin_limpar_leituras_antigas(
    p_meses       INT DEFAULT NULL,
    p_limite_lote INT DEFAULT 5000
)
RETURNS TABLE (
    excluidas               BIGINT,
    restantes_antigas       BIGINT,
    total_atual             BIGINT,
    data_corte              TIMESTAMPTZ,
    tamanho_tabela_leituras TEXT
)
SECURITY DEFINER
SET search_path = public, extensions
LANGUAGE plpgsql AS $$
DECLARE
    v_meses     INT;
    v_lote      INT := GREATEST(500, LEAST(25000, COALESCE(p_limite_lote, 5000)));
    v_cutoff    TIMESTAMPTZ;
    v_apagadas  BIGINT := 0;
    v_restantes BIGINT := 0;
    v_total     BIGINT := 0;
BEGIN
    IF NOT public.fn_is_master_admin() THEN
        RAISE EXCEPTION 'Sessão administrativa não autenticada.' USING ERRCODE = '42501';
    END IF;

    PERFORM set_config('statement_timeout', '25000', true);

    IF p_meses IS NOT NULL THEN
        v_meses := GREATEST(1, LEAST(36, p_meses));
    ELSE
        SELECT rc.meses_retencao INTO v_meses
        FROM public.retencao_config rc
        WHERE rc.id = 'config_retencao'
        LIMIT 1;
        v_meses := GREATEST(1, LEAST(36, COALESCE(v_meses, 2)));
    END IF;

    v_cutoff := NOW() - make_interval(months => v_meses);

    WITH alvo AS (
        SELECT l.id
        FROM public.leituras l
        WHERE l.created_at < v_cutoff
        ORDER BY l.created_at ASC
        LIMIT v_lote
    )
    DELETE FROM public.leituras l
    USING alvo a
    WHERE l.id = a.id;

    GET DIAGNOSTICS v_apagadas = ROW_COUNT;

    -- Verifica rapidamente se ainda existem leituras antigas (limitado para nunca dar timeout)
    SELECT COUNT(*) INTO v_restantes
    FROM (
        SELECT 1
        FROM public.leituras l
        WHERE l.created_at < v_cutoff
        LIMIT 100001
    ) sub;

    SELECT GREATEST(0, COALESCE(c.reltuples::BIGINT, 0))
    INTO v_total
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = 'leituras';

    UPDATE public.retencao_config
    SET ultima_limpeza_em = NOW(),
        ultimo_total_excluido = CASE
            WHEN v_apagadas > 0 THEN v_apagadas
            ELSE ultimo_total_excluido
        END,
        updated_at = NOW()
    WHERE id = 'config_retencao';

    RETURN QUERY SELECT
        v_apagadas,
        v_restantes,
        v_total,
        v_cutoff,
        pg_size_pretty(pg_total_relation_size('public.leituras'));
END;
$$;

-- Tenta agendar limpeza automática diária (03:00 UTC) caso pg_cron já esteja habilitado
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'thermolink_limpeza_leituras_diaria') THEN
            PERFORM cron.unschedule('thermolink_limpeza_leituras_diaria');
        END IF;
        PERFORM cron.schedule(
            'thermolink_limpeza_leituras_diaria',
            '0 3 * * *',
            'SELECT public.fn_limpar_leituras_antigas_auto();'
        );
    END IF;
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'pg_cron não habilitado neste projeto (limpeza manual e ao abrir o Admin funcionam normalmente).';
END $$;

-- ==============================================================================
-- 6. GRANTS DE EXECUÇÃO DAS RPCs SEGURAS
-- ==============================================================================
GRANT EXECUTE ON FUNCTION public.fn_admin_login(TEXT, TEXT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_admin_logout(TEXT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_admin_alterar_status_ceramica(TEXT, TEXT, TEXT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_admin_estatisticas_retencao(INT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_admin_salvar_config_retencao(INT, BOOLEAN) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_admin_limpar_leituras_antigas(INT, INT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_is_master_admin() TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_ceramica_esta_ativa(TEXT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_dispositivo_ceramica_ativa(BIGINT, TEXT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_verificar_status_ceramica(TEXT, TEXT) TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_registrar_ultimo_acesso_ceramica(TEXT, INT) TO anon, authenticated, service_role;

GRANT SELECT ON public.ceramicas TO anon, authenticated;
GRANT INSERT, UPDATE, DELETE ON public.ceramicas TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.fornos TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.dispositivos TO anon, authenticated;
GRANT SELECT, INSERT ON public.leituras TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.ceramica_contatos TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.whatsapp_config TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.whatsapp_logs TO anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.retencao_config TO anon, authenticated;
