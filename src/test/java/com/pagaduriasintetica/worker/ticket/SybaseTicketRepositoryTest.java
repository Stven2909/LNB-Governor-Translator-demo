package com.pagaduriasintetica.worker.ticket;

import com.pagaduriasintetica.worker.contract.ticket.TicketKey;
import com.zaxxer.hikari.HikariConfig;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import org.mockito.Mockito;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.sql.SQLTimeoutException;
import java.time.Duration;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.*;

class SybaseTicketRepositoryTest {

    private SybaseTicketProperties realSybaseProps(String tableName, boolean seedEnabled) {
        SybaseTicketProperties props = new SybaseTicketProperties();
        props.setEnabled(true);
        props.setSeedEnabled(seedEnabled);
        props.setTableName(tableName);
        props.setDefaultProvenance("REAL");
        props.setUrl("jdbc:sybase:Tds:sybase-dev.internal:5000/lnb");
        props.setUsername("lnb_readonly");
        props.setPassword("secret");
        return props;
    }

    @Test
    @DisplayName("HikariConfig: fuerza modo solo lectura cuando readOnly=true")
    void hikariConfig_configuraSoloLectura() {
        SybaseTicketProperties props = realSybaseProps("LOTTERY_TICKETS", false);
        props.setEnabled(false);
        SybaseTicketRepository repo = new SybaseTicketRepository(props, null);

        HikariConfig config = repo.buildHikariConfig(null, props.getUrl(), true);

        assertTrue(config.isReadOnly());
        assertEquals("SybaseTicketPool-Carlos", config.getPoolName());
    }

    @Test
    @DisplayName("JDBC real: fuerza conn.setReadOnly(true), ps.setQueryTimeout(8) y retorna REAL/SYBASE")
    void jdbcQuery_configuraReadOnlyYQueryTimeout8s() throws Exception {
        DataSource ds = Mockito.mock(DataSource.class);
        Connection conn = Mockito.mock(Connection.class);
        PreparedStatement ps = Mockito.mock(PreparedStatement.class);
        ResultSet rs = Mockito.mock(ResultSet.class);

        when(ds.getConnection()).thenReturn(conn);
        when(conn.prepareStatement(anyString())).thenReturn(ps);
        when(ps.executeQuery()).thenReturn(rs);
        when(rs.next()).thenReturn(true);
        when(rs.getBoolean("awarded")).thenReturn(true);
        when(rs.getString("ticket_number")).thenReturn("0012345678");
        when(rs.getString("prize_amount")).thenReturn("50.0000");
        when(rs.getString("prize_currency")).thenReturn("USD");
        when(rs.getString("prize_category")).thenReturn("CASH");
        when(rs.getString("collection_status")).thenReturn("PENDING");

        SybaseTicketProperties props = realSybaseProps("dbo.LOTTERY_TICKETS", false);
        SybaseTicketRepository repo = new SybaseTicketRepository(props, ds);

        TicketLookupResponse res = repo.findTicket(new TicketKey("LNB", "2026-10-15", "0012345678", "A", "5"));

        verify(conn).setReadOnly(true);
        verify(ps).setQueryTimeout(8);
        verify(conn).prepareStatement(argThat(sql -> sql.contains("FROM dbo.LOTTERY_TICKETS ")));
        assertTrue(res.found());
        assertTrue(res.awarded());
        assertEquals("50.00", res.prize().amount());
        assertEquals("REAL", res.provenance());
        assertEquals("SYBASE", res.source());
    }

    @Test
    @DisplayName("jConnect defensivo: tolera SQLFeatureNotSupportedException en conn.setReadOnly(true)")
    void jdbcQuery_toleraSqlFeatureNotSupportedEnSetReadOnly() throws Exception {
        DataSource ds = Mockito.mock(DataSource.class);
        Connection conn = Mockito.mock(Connection.class);
        PreparedStatement ps = Mockito.mock(PreparedStatement.class);
        ResultSet rs = Mockito.mock(ResultSet.class);

        when(ds.getConnection()).thenReturn(conn);
        doThrow(new SQLFeatureNotSupportedException("setReadOnly not supported")).when(conn).setReadOnly(true);
        when(conn.prepareStatement(anyString())).thenReturn(ps);
        when(ps.executeQuery()).thenReturn(rs);
        when(rs.next()).thenReturn(false);

        SybaseTicketProperties props = realSybaseProps("LOTTERY_TICKETS", false);
        SybaseTicketRepository repo = new SybaseTicketRepository(props, ds);

        TicketLookupResponse res = repo.findTicket(new TicketKey("LNB", "2026-10-15", "9999999999", null, null));

        verify(ps).setQueryTimeout(8);
        assertFalse(res.found());
        assertNull(res.prize());
        assertNull(res.collectionStatus());
        assertEquals("REAL", res.provenance());
        assertEquals("SYBASE", res.source());
    }

    @Test
    @DisplayName("Timeout SQL: SQLTimeoutException propaga SybaseTimeoutException sin degradar a semilla")
    void jdbcQuery_sqlTimeoutExceptionNoCaeASemilla() throws Exception {
        DataSource ds = Mockito.mock(DataSource.class);
        Connection conn = Mockito.mock(Connection.class);
        PreparedStatement ps = Mockito.mock(PreparedStatement.class);

        when(ds.getConnection()).thenReturn(conn);
        when(conn.prepareStatement(anyString())).thenReturn(ps);
        when(ps.executeQuery()).thenThrow(new SQLTimeoutException("Query exceeded 8s"));

        // Incluso si seedEnabled=true, un timeout de Sybase NO debe caer a semilla
        SybaseTicketProperties props = realSybaseProps("LOTTERY_TICKETS", true);
        props.setQueryTimeout(Duration.ofSeconds(8));
        SybaseTicketRepository repo = new SybaseTicketRepository(props, ds);

        SybaseTimeoutException ex = assertThrows(
                SybaseTimeoutException.class,
                () -> repo.findTicket(new TicketKey("LNB", "2026-10-15", "0012345678", null, null))
        );

        assertTrue(ex.getMessage().contains("8s"));
    }

    @Test
    @DisplayName("Invariante NOT_AWARDED: omite prize y collectionStatus aunque la fila tenga valor en BD")
    void jdbcQuery_notAwardedOmitePrizeYCollectionStatus() throws Exception {
        DataSource ds = Mockito.mock(DataSource.class);
        Connection conn = Mockito.mock(Connection.class);
        PreparedStatement ps = Mockito.mock(PreparedStatement.class);
        ResultSet rs = Mockito.mock(ResultSet.class);

        when(ds.getConnection()).thenReturn(conn);
        when(conn.prepareStatement(anyString())).thenReturn(ps);
        when(ps.executeQuery()).thenReturn(rs);
        when(rs.next()).thenReturn(true);
        when(rs.getBoolean("awarded")).thenReturn(false);
        when(rs.getString("ticket_number")).thenReturn("0011111111");
        when(rs.getString("collection_status")).thenReturn("UNPAID");

        SybaseTicketProperties props = realSybaseProps("LOTTERY_TICKETS", false);
        SybaseTicketRepository repo = new SybaseTicketRepository(props, ds);

        TicketLookupResponse res = repo.findTicket(new TicketKey("LNB", "2026-10-15", "0011111111", null, null));

        assertTrue(res.found());
        assertFalse(res.awarded());
        assertNull(res.prize());
        assertNull(res.collectionStatus());
        assertEquals("REAL", res.provenance());
        assertEquals("SYBASE", res.source());
    }

    @Test
    @DisplayName("Fail Closed: error SQL con seedEnabled=false lanza SybaseDatabaseUnavailableException (503)")
    void jdbcQuery_falloSqlConSeedDisabledLanza503() throws Exception {
        DataSource ds = Mockito.mock(DataSource.class);
        Connection conn = Mockito.mock(Connection.class);
        PreparedStatement ps = Mockito.mock(PreparedStatement.class);

        when(ds.getConnection()).thenReturn(conn);
        when(conn.prepareStatement(anyString())).thenReturn(ps);
        when(ps.executeQuery()).thenThrow(new SQLException("Connection reset by peer", "08S01"));

        SybaseTicketProperties props = realSybaseProps("LOTTERY_TICKETS", false);
        SybaseTicketRepository repo = new SybaseTicketRepository(props, ds);

        assertThrows(
                SybaseDatabaseUnavailableException.class,
                () -> repo.findTicket(new TicketKey("LNB", "2026-10-15", "0012345678", null, null))
        );
    }

    @Test
    @DisplayName("tableName vacío con enabled=false arranca sin fallo para Paso 1, agente y worker")
    void tableName_vacioConDisabledArrancaLimpio() {
        SybaseTicketProperties props = new SybaseTicketProperties();
        props.setEnabled(false);
        props.setSeedEnabled(false);
        props.setTableName("");

        assertDoesNotThrow(() -> new SybaseTicketRepository(props, null));
    }

    @Test
    @DisplayName("tableName inválido: rechaza inyección o espacios con IllegalStateException")
    void tableName_invalidoRechazado() {
        SybaseTicketProperties props = new SybaseTicketProperties();
        props.setEnabled(false);
        props.setTableName("LOTTERY_TICKETS; DROP TABLE USERS");

        assertThrows(IllegalStateException.class, () -> new SybaseTicketRepository(props, null));
        assertThrows(IllegalStateException.class, () -> SybaseTicketRepository.validateSafeTableName("tickets WHERE 1=1"));
        assertThrows(IllegalStateException.class, () -> SybaseTicketRepository.validateSafeTableName("1invalid"));
        assertThrows(IllegalStateException.class, () -> SybaseTicketRepository.validateSafeTableName(""));
    }

    @Test
    @DisplayName("tableName válido: acepta tabla simple, esquema.tabla y db.esquema.tabla")
    void tableName_validoAceptado() {
        assertEquals("LOTTERY_TICKETS", SybaseTicketRepository.validateSafeTableName(" LOTTERY_TICKETS "));
        assertEquals("dbo.LOTTERY_TICKETS", SybaseTicketRepository.validateSafeTableName("dbo.LOTTERY_TICKETS"));
        assertEquals("lnb_dev.dbo.LOTTERY_TICKETS", SybaseTicketRepository.validateSafeTableName("lnb_dev.dbo.LOTTERY_TICKETS"));
    }
}
