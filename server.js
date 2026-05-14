/**
 * ============================================================
 *  server.js — Job Automation Hybrid System
 *  Stack: Node.js 20 LTS + Express 5 + Socket.io 4 + pg
 *  Padrão: Clean Architecture + Repository Pattern
 * ============================================================
 */

'use strict';

// ─── Core Imports ────────────────────────────────────────────
import express                from 'express';
import http                   from 'http';
import { Server as SocketIO } from 'socket.io';
import { Pool }               from 'pg';
import helmet                 from 'helmet';
import cors                   from 'cors';
import rateLimit              from 'express-rate-limit';
import { z }                  from 'zod';
import pino                   from 'pino';
import pinoHttp               from 'pino-http';
import 'dotenv/config';
import { MonitorService }     from './MonitorService.js';
import { buildMonitorRouter } from './interRelacionamento/monitor.routes.js';

// ─── Logger ──────────────────────────────────────────────────
const logger = pino({
    level:     process.env.LOG_LEVEL ?? 'info',
    transport: process.env.NODE_ENV !== 'production'
        ? { target: 'pino-pretty', options: { colorize: true } }
        : undefined,
});

// ─── Constantes ──────────────────────────────────────────────
const GATILHO_77_THRESHOLD = parseInt(process.env.GATILHO_77_THRESHOLD ?? '77', 10);
const PORT                 = parseInt(process.env.PORT ?? '3000', 10);
const SCHEMA               = 'job_automation';

// ─── PostgreSQL Pool ──────────────────────────────────────────
const db = new Pool({
    host:     process.env.DB_HOST     ?? 'localhost',
    port:     parseInt(process.env.DB_PORT ?? '5433', 10),
    database: process.env.DB_NAME     ?? 'devcrow_db',
    user:     process.env.DB_USER     ?? 'postgres',
    password: process.env.DB_PASSWORD ?? '',
    max:      parseInt(process.env.DB_POOL_MAX ?? '20', 10),
    idleTimeoutMillis:    30_000,
    connectionTimeoutMillis: 5_000,
    ssl: process.env.DB_SSL === 'true' ? { rejectUnauthorized: false } : false,
    options: `--search_path=${SCHEMA},public`,
});

db.on('error', (err) => logger.error({ err }, '❌ Pool PostgreSQL — erro inesperado'));

// ─── Express + Socket.io Bootstrap ───────────────────────────
const app    = express();
const server = http.createServer(app);
const io     = new SocketIO(server, {
    cors: {
        origin:  process.env.CORS_ORIGINS?.split(',') ?? ['http://localhost:8081'],
        methods: ['GET', 'POST'],
    },
    connectionStateRecovery: { maxDisconnectionDuration: 2 * 60 * 1000 },
});

// ─── Middlewares Globais ──────────────────────────────────────
app.use(helmet());
app.use(cors({ origin: process.env.CORS_ORIGINS?.split(',') ?? '*' }));
app.use(express.json({ limit: '1mb' }));
app.use(pinoHttp({ logger }));

const limiter = rateLimit({
    windowMs: 60_000,
    max:      200,
    standardHeaders: true,
    legacyHeaders:   false,
    message: { error: 'Muitas requisições. Tente novamente em 1 minuto.' },
});
app.use(limiter);

const monitorService = new MonitorService({
    db,
    io,
    logger,
    threshold: GATILHO_77_THRESHOLD,
    intervalMs: parseInt(process.env.MONITOR_INTERVAL_MS ?? '15000', 10),
});

// ─── Roteador de Monitoramento ──────────────────────────────
app.use('/monitor', buildMonitorRouter({ db, io, monitorService, logger }));

// ─── Schemas Zod ─────────────────────────────────────────────

/** Payload enviado pelo robô ao registrar uma falha */
const FalhaPayloadSchema = z.object({
    session_id:       z.string().uuid(),
    candidatura_id:   z.string().uuid().optional(),
    plataforma:       z.enum(['linkedin','gupy','indeed','glassdoor','catho','infojobs','trampos','outro']),
    evento:           z.string().min(3).max(100).default('captcha_detectado'),
    tipo_desafio:     z.string().max(80).optional(),
    url_tentada:      z.string().url().optional(),
    status_http:      z.number().int().min(100).max(599).optional(),
    duracao_ms:       z.number().int().nonnegative().optional(),
    erro_codigo:      z.string().max(50).optional(),
    erro_mensagem:    z.string().max(500).optional(),
    screenshot_ref:   z.string().max(300).optional(),
    fingerprint_hash: z.string().length(64).optional(),
    bot_version:      z.string().max(30).optional(),
    metadados:        z.record(z.unknown()).default({}),
});

// ─── Repositório: Tentativas de Automação ────────────────────
const TentativasRepo = {

    /**
     * Registra um evento de falha na tabela tentativas_automacao.
     * @param {object} data - Payload validado pelo Zod
     * @returns {Promise<{id: number}>}
     */
    async registrarFalha(data) {
        const sql = `
            INSERT INTO tentativas_automacao (
                candidatura_id, session_id, evento, severidade, plataforma,
                url_tentada, status_http, duracao_ms,
                erro_codigo, erro_mensagem,
                tipo_desafio, screenshot_ref, fingerprint_hash,
                bot_version, metadados
            ) VALUES (
                $1,$2,$3,'erro',$4,
                $5,$6,$7,
                $8,$9,
                $10,$11,$12,
                $13,$14
            )
            RETURNING id
        `;
        const values = [
            data.candidatura_id   ?? null,
            data.session_id,
            data.evento,
            data.plataforma,
            data.url_tentada      ?? null,
            data.status_http      ?? null,
            data.duracao_ms       ?? null,
            data.erro_codigo      ?? null,
            data.erro_mensagem    ?? null,
            data.tipo_desafio     ?? null,
            data.screenshot_ref   ?? null,
            data.fingerprint_hash ?? null,
            data.bot_version      ?? null,
            JSON.stringify(data.metadados),
        ];
        const { rows } = await db.query(sql, values);
        return rows[0];
    },

    /**
     * Contabiliza falhas do tipo 'captcha_detectado' para uma session_id.
     * Retorna a contagem e metadados consolidados para o payload do Gatilho 77.
     */
    async contarFalhasDaSessao(sessionId) {
        const sql = `
            SELECT
                COUNT(*)::INT                              AS total_falhas,
                MIN(criado_em)                             AS primeira_falha,
                MAX(criado_em)                             AS ultima_falha,
                array_agg(DISTINCT plataforma::TEXT)       AS plataformas,
                array_agg(DISTINCT tipo_desafio)
                    FILTER (WHERE tipo_desafio IS NOT NULL) AS tipos_desafio,
                jsonb_agg(
                    jsonb_build_object(
                        'id',         id,
                        'evento',     evento,
                        'url',        url_tentada,
                        'desafio',    tipo_desafio,
                        'criado_em',  criado_em
                    )
                    ORDER BY criado_em
                )                                          AS historico
            FROM  tentativas_automacao
            WHERE  session_id = $1
              AND  evento      = 'captcha_detectado'
        `;
        const { rows } = await db.query(sql, [sessionId]);
        return rows[0];
    },

    /**
     * Verifica se o Gatilho 77 já foi disparado para esta sessão nesta janela.
     * Evita notificações duplicadas (idempotência).
     */
    async gatilho77JaDisparado(sessionId) {
        const sql = `
            SELECT id FROM gatilho_77_eventos
            WHERE  session_id   = $1
              AND  resolvido_em IS NULL
            LIMIT  1
        `;
        const { rows } = await db.query(sql, [sessionId]);
        return rows.length > 0;
    },

    /**
     * Persiste o evento do Gatilho 77 no banco.
     */
    async registrarGatilho77(sessionId, totalFalhas, payloadSnapshot, canal) {
        const sql = `
            INSERT INTO gatilho_77_eventos
                (session_id, total_falhas, payload_snapshot, notificacao_enviada, canal_notificacao)
            VALUES ($1, $2, $3, TRUE, $4)
            RETURNING id
        `;
        const { rows } = await db.query(sql, [
            sessionId,
            totalFalhas,
            JSON.stringify(payloadSnapshot),
            canal,
        ]);
        return rows[0];
    },
};

// ─── Serviço: Gatilho de 77 ───────────────────────────────────
const Gatilho77Service = {

    /**
     * Verifica o limiar e, se atingido, emite notificação via Socket.io.
     * Operação idempotente: não dispara novamente se já houver alerta aberto.
     *
     * @param {string}  sessionId  - UUID da sessão do robô
     * @param {SocketIO} io        - instância do Socket.io Server
     * @returns {Promise<{disparado: boolean, payload?: object}>}
     */
    async verificarEDisparar(sessionId, io) {
        const stats = await TentativasRepo.contarFalhasDaSessao(sessionId);

        if (!stats || stats.total_falhas < GATILHO_77_THRESHOLD) {
            return { disparado: false };
        }

        // Idempotência: não re-notifica sessão já aberta
        const jaDisparado = await TentativasRepo.gatilho77JaDisparado(sessionId);
        if (jaDisparado) {
            logger.warn({ sessionId }, '⚠️  Gatilho 77 já ativo para esta sessão. Ignorando re-disparo.');
            return { disparado: false };
        }

        // Monta payload de intervenção humana
        const payloadIntervencao = {
            evento:            'GATILHO_77_ATIVADO',
            nivel:             'CRITICO',
            session_id:        sessionId,
            total_falhas:      stats.total_falhas,
            limiar:            GATILHO_77_THRESHOLD,
            primeira_falha:    stats.primeira_falha,
            ultima_falha:      stats.ultima_falha,
            duracao_total_min: stats.ultima_falha && stats.primeira_falha
                ? Math.round((new Date(stats.ultima_falha) - new Date(stats.primeira_falha)) / 60_000)
                : 0,
            plataformas_afetadas: stats.plataformas      ?? [],
            tipos_desafio:        stats.tipos_desafio    ?? [],
            historico_eventos:    stats.historico        ?? [],
            acao_requerida:    'INTERVENÇÃO HUMANA — Sessão bloqueada por detecção de bot.',
            timestamp_alerta:  new Date().toISOString(),
        };

        // Persiste no banco
        const gatilhoEvento = await TentativasRepo.registrarGatilho77(
            sessionId,
            stats.total_falhas,
            payloadIntervencao,
            'socketio',
        );

        // Emite via Socket.io para todos os clientes no room de monitoramento
        io.to('monitoring').emit('gatilho_77', payloadIntervencao);

        // Emite também em broadcast geral com namespace diferenciado
        io.emit('alerta_critico', {
            tipo:    'GATILHO_77',
            resumo:  `Sessão ${sessionId} atingiu ${stats.total_falhas} falhas de bot.`,
            gatilho_id: gatilhoEvento.id,
        });

        logger.warn(
            { sessionId, totalFalhas: stats.total_falhas, gatilhoId: gatilhoEvento.id },
            '🚨 GATILHO DE 77 DISPARADO',
        );

        return { disparado: true, payload: payloadIntervencao };
    },
};

// ─── Socket.io: Gerenciamento de Conexões ────────────────────
io.on('connection', (socket) => {
    const clientId = socket.id;
    logger.info({ clientId }, '🔌 Cliente Socket.io conectado');

    // Robôs e dashboards entram no room de monitoramento
    socket.on('join_monitoring', (data) => {
        socket.join('monitoring');
        logger.info({ clientId, data }, '📡 Cliente entrou em monitoring');
        socket.emit('monitoring_joined', { status: 'ok', room: 'monitoring' });
    });

    // ACK de resolução humana do Gatilho 77
    socket.on('resolver_gatilho_77', async ({ gatilho_id, resolvido_por, notas }) => {
        try {
            await db.query(
                `UPDATE gatilho_77_eventos
                    SET resolvido_em = NOW(), resolvido_por = $1
                  WHERE id = $2`,
                [resolvido_por ?? 'humano', gatilho_id],
            );
            io.to('monitoring').emit('gatilho_77_resolvido', { gatilho_id, resolvido_por });
            logger.info({ gatilho_id, resolvido_por }, '✅ Gatilho 77 resolvido por humano');
        } catch (err) {
            logger.error({ err, gatilho_id }, 'Erro ao resolver Gatilho 77');
        }
    });

    socket.on('disconnect', (reason) => {
        logger.info({ clientId, reason }, '🔌 Cliente Socket.io desconectado');
    });
});

// ─── Rotas ───────────────────────────────────────────────────

// Health check
app.get('/health', async (_req, res) => {
    try {
        await db.query('SELECT 1');
        res.json({ status: 'ok', db: 'connected', uptime: process.uptime() });
    } catch {
        res.status(503).json({ status: 'degraded', db: 'disconnected' });
    }
});

/**
 * POST /automacao/falha
 *
 * Registra uma falha de bot/captcha detectada pelo robô.
 * Após persistir, verifica o Gatilho de 77 para a sessão.
 *
 * Body: FalhaPayloadSchema
 *
 * Responses:
 *   201 - falha registrada com sucesso
 *   202 - falha registrada + Gatilho 77 disparado
 *   400 - payload inválido
 *   500 - erro interno
 */
app.post('/automacao/falha', async (req, res) => {
    // 1. Validação do payload
    const parsed = FalhaPayloadSchema.safeParse(req.body);
    if (!parsed.success) {
        return res.status(400).json({
            error:   'Payload inválido',
            detalhes: parsed.error.flatten().fieldErrors,
        });
    }

    const data = parsed.data;

    // 2. Inicia transação para garantir consistência
    const client = await db.connect();
    try {
        await client.query('BEGIN');

        // 2a. Registra a tentativa de automação
        const tentativa = await TentativasRepo.registrarFalha(data);
        logger.info(
            { tentativaId: tentativa.id, sessionId: data.session_id, plataforma: data.plataforma },
            '📋 Falha de automação registrada',
        );

        await client.query('COMMIT');
    } catch (err) {
        await client.query('ROLLBACK');
        logger.error({ err }, 'Erro ao registrar falha no banco');
        return res.status(500).json({ error: 'Erro interno ao persistir falha.' });
    } finally {
        client.release();
    }

    // 3. Verifica Gatilho de 77 (fora da transação principal para não bloquear)
    let gatilhoInfo = null;
    try {
        const resultado = await Gatilho77Service.verificarEDisparar(data.session_id, io);
        if (resultado.disparado) {
            gatilhoInfo = resultado.payload;
        }
    } catch (err) {
        // Não falha o request por causa do gatilho — apenas loga
        logger.error({ err }, 'Erro ao verificar Gatilho 77');
    }

    // 4. Resposta
    if (gatilhoInfo) {
        return res.status(202).json({
            mensagem:       'Falha registrada. GATILHO DE 77 DISPARADO — intervenção humana requerida.',
            gatilho_ativo:  true,
            session_id:     data.session_id,
            alerta:         gatilhoInfo,
        });
    }

    return res.status(201).json({
        mensagem:      'Falha de automação registrada com sucesso.',
        gatilho_ativo: false,
        session_id:    data.session_id,
    });
});

/**
 * GET /automacao/sessao/:sessionId/status
 * Retorna estatísticas de falhas de uma sessão e se o gatilho está ativo.
 */
app.get('/automacao/sessao/:sessionId/status', async (req, res) => {
    const { sessionId } = req.params;

    // Valida UUID
    if (!z.string().uuid().safeParse(sessionId).success) {
        return res.status(400).json({ error: 'session_id inválido.' });
    }

    try {
        const [stats, gatilhoAtivo] = await Promise.all([
            TentativasRepo.contarFalhasDaSessao(sessionId),
            TentativasRepo.gatilho77JaDisparado(sessionId),
        ]);

        res.json({
            session_id:        sessionId,
            total_falhas_bot:  stats?.total_falhas   ?? 0,
            primeira_falha:    stats?.primeira_falha ?? null,
            ultima_falha:      stats?.ultima_falha   ?? null,
            plataformas:       stats?.plataformas    ?? [],
            limiar_gatilho:    GATILHO_77_THRESHOLD,
            gatilho_ativo:     gatilhoAtivo,
            pct_ate_gatilho:   Math.min(
                100,
                Math.round(((stats?.total_falhas ?? 0) / GATILHO_77_THRESHOLD) * 100),
            ),
        });
    } catch (err) {
        logger.error({ err, sessionId }, 'Erro ao consultar status da sessão');
        res.status(500).json({ error: 'Erro interno.' });
    }
});

/**
 * GET /automacao/gatilhos
 * Lista todos os eventos do Gatilho 77 não resolvidos (para dashboard humano).
 */
app.get('/automacao/gatilhos', async (_req, res) => {
    try {
        const { rows } = await db.query(`
            SELECT id, session_id, total_falhas, canal_notificacao,
                   payload_snapshot, criado_em
            FROM   gatilho_77_eventos
            WHERE  resolvido_em IS NULL
            ORDER  BY criado_em DESC
            LIMIT  100
        `);
        res.json({ total: rows.length, itens: rows });
    } catch (err) {
        logger.error({ err }, 'Erro ao listar gatilhos');
        res.status(500).json({ error: 'Erro interno.' });
    }
});

// ─── Tratamento de Erros Global ───────────────────────────────
app.use((err, _req, res, _next) => {
    logger.error({ err }, 'Erro não tratado');
    res.status(500).json({ error: 'Erro interno no servidor.' });
});

// ─── Graceful Shutdown ────────────────────────────────────────
async function gracefulShutdown(signal) {
    logger.info({ signal }, '⚡ Iniciando graceful shutdown...');
    monitorService.stop();
    server.close(async () => {
        try {
            await db.end();
            logger.info('✅ Pool PostgreSQL encerrado.');
        } catch (err) {
            logger.error({ err }, 'Erro ao encerrar pool.');
        }
        process.exit(0);
    });
    // Força encerramento após 10s
    setTimeout(() => process.exit(1), 10_000);
}

process.on('SIGTERM', () => gracefulShutdown('SIGTERM'));
process.on('SIGINT',  () => gracefulShutdown('SIGINT'));

// ─── Start ────────────────────────────────────────────────────
server.listen(PORT, () => {
    monitorService.start();
    logger.info(
        { port: PORT, threshold: GATILHO_77_THRESHOLD, env: process.env.NODE_ENV ?? 'development' },
        `🚀 Job Automation Server rodando na porta ${PORT}`,
    );
});

export { app, server, io, db };
