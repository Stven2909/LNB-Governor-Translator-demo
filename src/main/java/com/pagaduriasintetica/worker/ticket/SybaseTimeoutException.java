package com.pagaduriasintetica.worker.ticket;

/**
 * Excepción lanzada cuando la consulta JDBC a Sybase excede el timeout configurado.
 * Mapea a HTTP 504 GATEWAY_TIMEOUT (WS_TIMEOUT) sin degradar a semilla.
 */
public class SybaseTimeoutException extends RuntimeException {
    public SybaseTimeoutException(String message) {
        super(message);
    }

    public SybaseTimeoutException(String message, Throwable cause) {
        super(message, cause);
    }
}
