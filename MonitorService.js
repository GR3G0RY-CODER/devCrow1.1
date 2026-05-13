/**
 * MonitorService.js
 *
 * Serviço de monitoramento do status_candidatura.
 * Quando falha_bot atingir o limiar, emite ALERTA_INTERVENCAO_HUMANA via Socket.IO.
 */

'use strict';

export class MonitorService {
    constructor({ db, io, logger, threshold = 77, intervalMs = 15_000 }) {
        this.db = db;
        this.io = io;
        this.logger = logger;
        this.threshold = threshold;
        this.intervalMs = intervalMs;
        this.timer = null;
        this.alertEmitted = false;
    }

    async checkOnce() {
        const { rows } = await this.db.query(`
            SELECT COUNT(*)::INT AS total_falhas
            FROM   status_candidatura
            WHERE  status = 'falha_bot'
        `);

        const totalFalhas = rows[0]?.total_falhas ?? 0;

        if (totalFalhas < this.threshold) {
            this.alertEmitted = false;
            return { disparado: false, totalFalhas };
        }

        if (this.alertEmitted) {
            return { disparado: false, totalFalhas };
        }

        const payload = {
            evento: 'ALERTA_INTERVENCAO_HUMANA',
            nivel: 'CRITICO',
            limiar: this.threshold,
            total_falhas: totalFalhas,
            timestamp_alerta: new Date().toISOString(),
            acao_requerida: 'Pausa do loop e revisão humana da fila de candidaturas.',
        };

        this.io.to('monitoring').emit('ALERTA_INTERVENCAO_HUMANA', payload);
        this.io.emit('ALERTA_INTERVENCAO_HUMANA', payload);

        this.logger.warn({ totalFalhas, threshold: this.threshold }, '⚠️ ALERTA_INTERVENCAO_HUMANA emitido');
        this.alertEmitted = true;

        return { disparado: true, totalFalhas, payload };
    }

    start() {
        if (this.timer) {
            return;
        }

        this.timer = setInterval(() => {
            this.checkOnce().catch((err) => {
                this.logger.error({ err }, 'Erro ao executar MonitorService');
            });
        }, this.intervalMs);

        this.checkOnce().catch((err) => {
            this.logger.error({ err }, 'Erro na verificação inicial do MonitorService');
        });
    }

    stop() {
        if (this.timer) {
            clearInterval(this.timer);
            this.timer = null;
        }
    }
}