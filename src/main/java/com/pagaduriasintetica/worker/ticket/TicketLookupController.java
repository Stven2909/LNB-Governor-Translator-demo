package com.pagaduriasintetica.worker.ticket;

import com.pagaduriasintetica.worker.agent.CorrelationId;
import com.pagaduriasintetica.worker.contract.ticket.TicketKey;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.annotation.Profile;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.util.StringUtils;
import org.springframework.web.bind.annotation.*;

import java.util.Map;
import java.util.UUID;

/**
 * Endpoint del WS de boletos (rol E1).
 *
 * <p>Se activa solo con el perfil {@code carlos}, que es el que representa el rol WS. Es la
 * simetria de {@code TicketAgentController}, que se excluye de ese mismo perfil: cada servicio
 * expone unicamente su propio contrato. Con esto, el servicio del agente responde 404 en
 * {@code /api/v1/tickets/*} y el servicio del WS responde 404 en {@code /api/v1/agent/*}, de modo
 * que un error de URL no puede devolver el dato de negocio del rol equivocado.</p>
 */
@RestController
@RequestMapping("/api/v1/tickets")
@Profile("carlos")
public class TicketLookupController {

    private static final Logger log = LoggerFactory.getLogger(TicketLookupController.class);

    private final TicketLookupService service;

    public TicketLookupController(TicketLookupService service) {
        this.service = service;
    }

    @PostMapping("/lookup")
    public ResponseEntity<?> lookup(
            @RequestBody TicketLookupRequest request,
            HttpServletRequest httpRequest,
            HttpServletResponse httpResponse) {

        String resolvedTraceId = CorrelationId.resolve(httpRequest);
        String correlationId = StringUtils.hasText(resolvedTraceId) ? resolvedTraceId : UUID.randomUUID().toString();

        // Ecoar obligatoriamente headers de correlación distribuida
        httpResponse.setHeader("X-Correlation-Id", correlationId);
        httpResponse.setHeader("X-Request-Id", correlationId);

        if (request == null ||
                !StringUtils.hasText(request.getLotteryCode()) ||
                !StringUtils.hasText(request.getDrawNumber()) ||
                !StringUtils.hasText(request.getTicketNumber())) {

            log.warn("[correlationId={}] Consulta de boleto rechazada por datos incompletos", correlationId);
            return ResponseEntity.badRequest().body(Map.of(
                    "correlationId", correlationId,
                    "code", "INVALID_INPUT",
                    "message", "Campos obligatorios requeridos: lotteryCode, drawNumber, ticketNumber"
            ));
        }

        TicketKey key = request.toTicketKey();
        log.info("[correlationId={}] Procesando consulta de boleto: lottery={}, draw={}, ticket={}",
                correlationId, key.lotteryCode(), key.drawNumber(), key.ticketNumber());

        try {
            TicketLookupResponse response = service.lookup(key, correlationId);
            if (response == null) {
                response = service.lookup(key);
            }
            if (response == null) {
                log.error("[correlationId={}] Respuesta nula del servicio para boleto {}", correlationId, key.ticketNumber());
                return ResponseEntity.status(HttpStatus.BAD_GATEWAY).body(Map.of(
                        "error", "DATA_INTEGRITY_ERROR",
                        "message", "Respuesta nula del servicio de consulta de boletos",
                        "correlationId", correlationId
                ));
            }
            log.info("[correlationId={}] Resultado para boleto {}: found={}, awarded={}, provenance={}, source={}",
                    correlationId, key.ticketNumber(), response.found(), response.awarded(), response.provenance(), response.source());
            return ResponseEntity.ok(response);
        } catch (AppsScriptTimeoutException e) {
            log.error("[correlationId={}] Timeout consultando Apps Script (HTTP 504 WS_TIMEOUT): {}", correlationId, e.getMessage());
            return ResponseEntity.status(HttpStatus.GATEWAY_TIMEOUT).body(Map.of(
                    "code", "WS_TIMEOUT",
                    "message", "Timeout al consultar Apps Script",
                    "correlationId", correlationId
            ));
        } catch (AppsScriptDataIntegrityException e) {
            log.error("[correlationId={}] Inconsistencia de datos en Apps Script (HTTP 502 DATA_INTEGRITY_ERROR): {}", correlationId, e.getMessage());
            return ResponseEntity.status(HttpStatus.BAD_GATEWAY).body(Map.of(
                    "error", "DATA_INTEGRITY_ERROR",
                    "message", "Inconsistencia de datos en Apps Script: " + e.getMessage(),
                    "correlationId", correlationId
            ));
        } catch (AppsScriptException e) {
            log.error("[correlationId={}] Fallo upstream Apps Script (HTTP 502 WS_ERROR): {}", correlationId, e.getMessage());
            return ResponseEntity.status(HttpStatus.BAD_GATEWAY).body(Map.of(
                    "code", "WS_ERROR",
                    "error", "UPSTREAM_ERROR",
                    "message", "Fallo al consultar Apps Script: " + e.getMessage(),
                    "correlationId", correlationId
            ));
        } catch (SybaseTimeoutException e) {
            log.error("[correlationId={}] Timeout consultando Sybase (HTTP 504 WS_TIMEOUT): {}", correlationId, e.getMessage());
            return ResponseEntity.status(HttpStatus.GATEWAY_TIMEOUT).body(Map.of(
                    "code", "WS_TIMEOUT",
                    "message", "Timeout al consultar Sybase",
                    "correlationId", correlationId
            ));
        } catch (SybaseDatabaseUnavailableException e) {
            log.error("[correlationId={}] Fallo seguro (Fail Closed - Pool Sybase no disponible): {}", correlationId, e.getMessage());
            return ResponseEntity.status(HttpStatus.SERVICE_UNAVAILABLE).body(Map.of(
                    "error", "DATABASE_UNAVAILABLE",
                    "message", "Pool Sybase no disponible",
                    "correlationId", correlationId
            ));
        } catch (SybaseDataIntegrityException e) {
            log.error("[correlationId={}] Inconsistencia de datos en Sybase: {}", correlationId, e.getMessage());
            return ResponseEntity.status(HttpStatus.BAD_GATEWAY).body(Map.of(
                    "error", "DATA_INTEGRITY_ERROR",
                    "message", "Inconsistencia de datos en Sybase: " + e.getMessage(),
                    "correlationId", correlationId
            ));
        }
    }

    @GetMapping("/status")
    public ResponseEntity<Map<String, Object>> getStatus() {
        return ResponseEntity.ok(service.getPoolStatus());
    }
}
