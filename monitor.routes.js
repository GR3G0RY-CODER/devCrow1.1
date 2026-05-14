// ===========================================================================
//  PATCH: rotas de monitoramento e controlo de intervenção humana
//  Ficheiro: monitor.routes.js
//  Integração: importar e montar em server.js com:
//
//    import { buildMonitorRouter } from './monitor.routes.js';
//    app.use('/monitor', buildMonitorRouter({ db, io, monitorService, logger }));
//
//  Estas rotas complementam o MonitorService.js existente, expondo endpoints
//  REST para o dashboard humano e para o sinal de retoma do agente Python.
// ===========================================================================

'use strict';

import { Router } from 'express';
import { z }      from 'zod';

/**
 * Constrói o router de monitoramento injectando as dependências do server.js.
 *
 * @param {object} deps
 * @param {import('pg').Pool}    deps.db
 * @param {import('socket.io').Server} deps.io
 * @param {import('./MonitorService.js').MonitorService} deps.monitorService
 * @param {import('pino').Logger} deps.logger
 * @returns {Router}
 */
export function buildMonitorRouter({ db, io, monitorService, logger }) {

    const router = Router();

    // ─────────────────────────────────────────────────────────────────────────
    // GET /monitor/status
    // Retorna snapshot em tempo real: contagem de falhas_bot, estado do gatilho
    // e se existe alguma sessão de agente conectada via Socket.io.
    // ─────────────────────────────────────────────────────────────────────────
    router.get('/status', async (_req, res) => {
        try {
            // 1. Contagem global de falha_bot em status_candidatura
            const { rows: scRows } = await db.query(`
                SELECT
                    COUNT(*)::INT                          AS total_falha_bot,
                    COUNT(*) FILTER (WHERE requer_humano)::INT AS aguardando_humano,
                    MAX(criado_em)                         AS ultima_falha_em
                FROM  job_automation.status_candidatura
                WHERE  status = 'falha_bot'
            `);

            // 2. Gatilhos abertos (não resolvidos)
            const { rows: g77Rows } = await db.query(`
                SELECT id, session_id, total_falhas, criado_em
                FROM   job_automation.gatilho_77_eventos
                WHERE  resolvido_em IS NULL
                ORDER  BY criado_em DESC
                LIMIT  10
            `);

            // 3. Verifica limiar do MonitorService em memória
            const { disparado, totalFalhas } = await monitorService.checkOnce()
                .catch(() => ({ disparado: false, totalFalhas: 0 }));

            // 4. Sockets conectados no room de monitoring
            const monitoringRoom = io.sockets.adapter.rooms.get('monitoring');
            const agentesConectados = monitoringRoom ? monitoringRoom.size : 0;

            res.json({
                timestamp:            new Date().toISOString(),
                total_falha_bot:      scRows[0]?.total_falha_bot      ?? 0,
                aguardando_humano:    scRows[0]?.aguardando_humano     ?? 0,
                ultima_falha_em:      scRows[0]?.ultima_falha_em       ?? null,
                gatilho_77: {
                    limiar:           monitorService.threshold,
                    disparado:        disparado,
                    total_falhas_mem: totalFalhas,
                    alertas_abertos:  g77Rows,
                },
                socketio: {
                    agentes_conectados: agentesConectados,
                },
            });
        } catch (err) {
            logger.error({ err }, '[monitor] Erro ao buscar status');
            res.status(500).json({ error: 'Erro interno ao buscar status do monitor.' });
        }
    });

    // ─────────────────────────────────────────────────────────────────────────
    // POST /monitor/agente/retomar
    // Emite o evento de retoma para o(s) agente(s) Python conectados.
    // O AlertPauseGate do automator.py escuta 'gatilho_77_resolvido' e
    // 'ALERTA_INTERVENCAO_HUMANA_RESOLVIDO' para limpar o pause_event.
    //
    // Body (opcional):
    //   { "session_id": "uuid", "resolvido_por": "nome", "gatilho_id": "uuid", "notas": "..." }
    // ─────────────────────────────────────────────────────────────────────────
    const RetomadaSchema = z.object({
        session_id:    z.string().uuid().optional(),
        gatilho_id:    z.string().uuid().optional(),
        resolvido_por: z.string().max(100).default('operador_humano'),
        notas:         z.string().max(500).optional(),
    });

    router.post('/agente/retomar', async (req, res) => {
        const parsed = RetomadaSchema.safeParse(req.body ?? {});
        if (!parsed.success) {
            return res.status(400).json({
                error:    'Payload inválido.',
                detalhes: parsed.error.flatten().fieldErrors,
            });
        }

        const { session_id, gatilho_id, resolvido_por, notas } = parsed.data;

        // 1. Persistir resolução no banco (se um gatilho_id foi informado)
        let dbUpdated = false;
        if (gatilho_id) {
            try {
                const { rowCount } = await db.query(
                    `UPDATE job_automation.gatilho_77_eventos
                        SET resolvido_em = NOW(),
                            resolvido_por = $1
                      WHERE id = $2
                        AND resolvido_em IS NULL`,
                    [resolvido_por, gatilho_id],
                );
                dbUpdated = rowCount > 0;
            } catch (err) {
                logger.error({ err, gatilho_id }, '[monitor] Erro ao persistir resolução do gatilho');
            }
        }

        // 2. Reseta o flag em memória do MonitorService para que ele possa
        //    disparar novamente se o limiar for atingido numa sessão futura
        monitorService.alertEmitted = false;

        // 3. Monta payload de retoma
        const resumePayload = {
            evento:        'AGENTE_RETOMADA_AUTORIZADA',
            session_id:    session_id ?? null,
            gatilho_id:    gatilho_id ?? null,
            resolvido_por: resolvido_por,
            notas:         notas ?? null,
            timestamp:     new Date().toISOString(),
        };

        // 4. Emite eventos Socket.io que o AlertPauseGate do Python escuta
        if (session_id) {
            // Notifica especificamente aquela sessão (room individual)
            io.to('monitoring').emit('gatilho_77_resolvido',             resumePayload);
            io.to('monitoring').emit('ALERTA_INTERVENCAO_HUMANA_RESOLVIDO', resumePayload);
        } else {
            // Broadcast geral — retoma todos os agentes pausados
            io.emit('gatilho_77_resolvido',             resumePayload);
            io.emit('ALERTA_INTERVENCAO_HUMANA_RESOLVIDO', resumePayload);
        }

        logger.info(
            { session_id, gatilho_id, resolvido_por, dbUpdated },
            '✅ [monitor] Sinal de retoma enviado ao(s) agente(s) Python.',
        );

        res.json({
            mensagem:       'Sinal de retoma emitido com sucesso.',
            session_id:     session_id ?? 'broadcast',
            gatilho_id:     gatilho_id ?? null,
            db_atualizado:  dbUpdated,
            payload_emitido: resumePayload,
        });
    });

    // ─────────────────────────────────────────────────────────────────────────
    // POST /monitor/agente/pausar
    // Dispara manualmente o evento de pausa sem depender do limiar de 77.
    // Útil para manutenção programada ou override operacional.
    // ─────────────────────────────────────────────────────────────────────────
    const PausaManualSchema = z.object({
        session_id: z.string().uuid().optional(),
        motivo:     z.string().max(300).default('Pausa manual solicitada pelo operador.'),
    });

    router.post('/agente/pausar', (req, res) => {
        const parsed = PausaManualSchema.safeParse(req.body ?? {});
        if (!parsed.success) {
            return res.status(400).json({ error: 'Payload inválido.', detalhes: parsed.error.flatten().fieldErrors });
        }

        const { session_id, motivo } = parsed.data;

        const pausePayload = {
            evento:        'ALERTA_INTERVENCAO_HUMANA',
            nivel:         'MANUAL',
            session_id:    session_id ?? null,
            total_falhas:  0,
            limiar:        monitorService.threshold,
            acao_requerida: motivo,
            timestamp_alerta: new Date().toISOString(),
        };

        monitorService.alertEmitted = true;

        io.to('monitoring').emit('ALERTA_INTERVENCAO_HUMANA', pausePayload);
        if (!session_id) {
            io.emit('ALERTA_INTERVENCAO_HUMANA', pausePayload);
        }

        logger.warn({ session_id, motivo }, '⏸️  [monitor] Pausa manual disparada pelo operador.');

        res.json({ mensagem: 'Sinal de pausa emitido.', payload: pausePayload });
    });

    // ─────────────────────────────────────────────────────────────────────────
    // GET /monitor/historico
    // Retorna histórico paginado de eventos do Gatilho 77 (resolvidos e abertos).
    // ─────────────────────────────────────────────────────────────────────────
    router.get('/historico', async (req, res) => {
        const page  = Math.max(1, parseInt(req.query.page  ?? '1',  10));
        const limit = Math.min(50, parseInt(req.query.limit ?? '20', 10));
        const offset = (page - 1) * limit;

        try {
            const { rows } = await db.query(`
                SELECT
                    id,
                    session_id,
                    total_falhas,
                    canal_notificacao,
                    notificacao_enviada,
                    resolvido_em,
                    resolvido_por,
                    criado_em,
                    (resolvido_em IS NOT NULL) AS resolvido,
                    EXTRACT(EPOCH FROM (resolvido_em - criado_em))::INT AS tempo_resolucao_s
                FROM   job_automation.gatilho_77_eventos
                ORDER  BY criado_em DESC
                LIMIT  $1 OFFSET $2
            `, [limit, offset]);

            const { rows: countRows } = await db.query(
                'SELECT COUNT(*)::INT AS total FROM job_automation.gatilho_77_eventos'
            );

            res.json({
                pagina:   page,
                por_pagina: limit,
                total:    countRows[0].total,
                itens:    rows,
            });
        } catch (err) {
            logger.error({ err }, '[monitor] Erro ao buscar histórico');
            res.status(500).json({ error: 'Erro interno.' });
        }
    });

    return router;
}
