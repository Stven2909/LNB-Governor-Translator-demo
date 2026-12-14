package com.pagaduriasintetica.worker.ticket;

import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.stereotype.Component;

import java.time.Duration;

@Component
@ConfigurationProperties(prefix = "app.sybase.ticket")
public class SybaseTicketProperties {

    private boolean enabled = false;
    private boolean seedEnabled = false;
    private String url = "";
    private String driverClassName = "com.sybase.jdbc4.jdbc.SybDriver";
    private String username = "";
    private String password = "";
    private int poolSize = 5;
    private Duration connectionTimeout = Duration.ofSeconds(3);
    private Duration initializationFailTimeout = Duration.ofSeconds(10);
    private Duration queryTimeout = Duration.ofSeconds(8);
    // Sin default: la tabla/vista real de Sybase la confirma IT LNB. Con enabled=true se exige
    // APP_SYBASE_TICKET_TABLE y el validador de arranque falla si viene vacia.
    private String tableName = "";
    private String defaultProvenance = "SYNTHETIC";

    public boolean isEnabled() { return enabled; }
    public void setEnabled(boolean enabled) { this.enabled = enabled; }

    public boolean isSeedEnabled() { return seedEnabled; }
    public void setSeedEnabled(boolean seedEnabled) { this.seedEnabled = seedEnabled; }

    public String getUrl() { return url; }
    public void setUrl(String url) { this.url = url; }

    public String getDriverClassName() { return driverClassName; }
    public void setDriverClassName(String driverClassName) { this.driverClassName = driverClassName; }

    public String getUsername() { return username; }
    public void setUsername(String username) { this.username = username; }

    public String getPassword() { return password; }
    public void setPassword(String password) { this.password = password; }

    public int getPoolSize() { return poolSize; }
    public void setPoolSize(int poolSize) { this.poolSize = poolSize; }

    public Duration getConnectionTimeout() { return connectionTimeout; }
    public void setConnectionTimeout(Duration connectionTimeout) { this.connectionTimeout = connectionTimeout; }

    public Duration getInitializationFailTimeout() { return initializationFailTimeout; }
    public void setInitializationFailTimeout(Duration initializationFailTimeout) { this.initializationFailTimeout = initializationFailTimeout; }

    public Duration getQueryTimeout() { return queryTimeout; }
    public void setQueryTimeout(Duration queryTimeout) { this.queryTimeout = queryTimeout; }

    public String getTableName() { return tableName; }
    public void setTableName(String tableName) { this.tableName = tableName; }

    public String getDefaultProvenance() { return defaultProvenance; }
    public void setDefaultProvenance(String defaultProvenance) { this.defaultProvenance = defaultProvenance; }
}
