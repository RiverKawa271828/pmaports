/* meizu-gnss-loc.c - Meizu 20 (SM8550/kalama) GNSS daemon.
 *
 * Newer Snapdragon LOC engines are AFW-gated and NMEA-less: QMI_LOC_START is
 * rejected with GENERAL_FAILURE unless the client first registers events with
 * a client string id + AFW client type, then selects an operation mode.
 * NMEA type configuration answers NotSupported (94) on such engines, so we
 * synthesise NMEA ourselves from position reports.
 *
 * Flow: allocate LOC client -> engine lock none -> REGISTER_EVENTS (MHAL/AFW)
 *       -> inject XTRA predicted orbits (optional file) -> operation mode
 *       -> START -> stream $GPGGA/$GPRMC to a unix socket (default
 *       /run/gnss-share.sock, consumed by geoclue's network-nmea source).
 *
 * Build: cc -O2 -o meizu-gnss-loc meizu-gnss-loc.c $(pkg-config --cflags --libs qmi-glib)
 */
/* meizu-gnss-loc.c - Meizu 20 (SM8550/kalama) GNSS daemon.
 *
 * Newer Snapdragon LOC engines are AFW-gated and NMEA-less: QMI_LOC_START is
 * rejected with GENERAL_FAILURE unless the client first registers events with
 * a client string id + AFW client type, then selects an operation mode.
 * NMEA type configuration answers NotSupported (94) on such engines, so we
 * synthesise NMEA ourselves from position reports.
 *
 * Flow: allocate LOC client -> engine lock none -> REGISTER_EVENTS (MHAL/AFW)
 *       -> inject XTRA predicted orbits (optional file) -> operation mode
 *       -> START -> stream $GPGGA/$GPRMC to a unix socket (default
 *       /run/gnss-share.sock, consumed by geoclue's network-nmea source).
 *
 * Build: cc -O2 -o meizu-gnss-loc meizu-gnss-loc.c $(pkg-config --cflags --libs qmi-glib)
 */
/* loc_client.c - AFW-gated Snapdragon GNSS bring-up probe (mainline, QRTR/QMI LOC).
 * Sequence (upstream ModemManager AFW patch order):
 *   register-events(name="MHAL", type=AFW, mask) -> set-operation-mode(MSB) -> start
 * then prints position reports until timeout.
 * Build: cc -O2 -o loc_client loc_client.c $(pkg-config --cflags --libs qmi-glib)
 */
#define _GNU_SOURCE
#include <libqmi-glib.h>
#include <libqrtr-glib.h>
#include <gio/gio.h>
#include <glib-unix.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>
#include <math.h>

static GMainLoop *loop;
static QmiDevice *device;
static QmiClientLoc *loc;
static guint8 cid;
static guint seconds = 60;
static const char *nmea_path;
static QmiLocOperationMode opmode = QMI_LOC_OPERATION_MODE_MSB;
static GArray *xtra;              /* optional XTRA database to inject */
static guint xtra_off;
static guint16 xtra_part;
static guint16 xtra_parts;
static guint fixes;

static void
fail (const gchar *what, GError *error)
{
    g_printerr ("FAIL: %s: %s\n", what, error ? error->message : "unknown");
    g_main_loop_quit (loop);
}

static gboolean
on_timeout (gpointer user_data)
{
    g_print ("TIMEOUT after %u s (fixes=%u)\n", seconds, fixes);
    g_main_loop_quit (loop);
    return G_SOURCE_REMOVE;
}

static int nmea_fd = -1;
static int nmea_clients[8];
static int nmea_nclients;

static void
nmea_init (const char *path)
{
    struct sockaddr_un sa;

    unlink (path);
    nmea_fd = socket (AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0);
    memset (&sa, 0, sizeof (sa));
    sa.sun_family = AF_UNIX;
    g_strlcpy (sa.sun_path, path, sizeof (sa.sun_path));
    if (bind (nmea_fd, (struct sockaddr *) &sa, sizeof (sa)) < 0 ||
        listen (nmea_fd, 4) < 0) {
        g_printerr ("nmea: cannot listen on %s: %m\n", path);
        nmea_fd = -1;
        return;
    }
    chmod (path, 0666);
    g_print ("NMEA socket listening on %s\n", path);
}

static void
nmea_send (const char *body)
{
    char line[160];
    guint8 cs = 0;
    guint i;

    for (i = 0; body[i]; i++)
        cs ^= (guint8) body[i];
    g_snprintf (line, sizeof (line), "$%s*%02X\r\n", body, cs);

    while (nmea_fd >= 0 && nmea_nclients < 8) {
        int c = accept (nmea_fd, NULL, NULL);
        if (c < 0)
            break;
        nmea_clients[nmea_nclients++] = c;
        g_print ("NMEA client connected (%d)\n", nmea_nclients);
    }
    for (i = 0; i < (guint) nmea_nclients; i++) {
        if (write (nmea_clients[i], line, strlen (line)) < 0) {
            close (nmea_clients[i]);
            nmea_clients[i] = nmea_clients[--nmea_nclients];
            i--;
        }
    }
}

static void
nmea_fix (gdouble lat, gdouble lon, gfloat alt, gfloat acc)
{
    char gga[120], rmc[120];
    gchar ns, ew;
    gdouble alat = fabs (lat), alon = fabs (lon);
    gint latd = (gint) alat, lond = (gint) alon;
    time_t now = time (NULL);
    struct tm tmv;
    gchar tbuf[16], dbuf[16];
    gfloat hdop = acc / 5.0f;

    gmtime_r (&now, &tmv);
    ns = lat >= 0 ? 'N' : 'S';
    ew = lon >= 0 ? 'E' : 'W';
    g_snprintf (tbuf, sizeof (tbuf), "%02d%02d%05.2f", tmv.tm_hour, tmv.tm_min,
                tmv.tm_sec + 0.0);
    g_snprintf (dbuf, sizeof (dbuf), "%02d%02d%02d", tmv.tm_mday, tmv.tm_mon + 1,
                (tmv.tm_year + 1900) % 100);

    g_snprintf (gga, sizeof (gga),
                "GPGGA,%s,%02d%07.4f,%c,%03d%07.4f,%c,1,08,%.1f,%.1f,M,0.0,M,,",
                tbuf, latd, (alat - latd) * 60.0, ns,
                lond, (alon - lond) * 60.0, ew, hdop, alt);
    g_snprintf (rmc, sizeof (rmc),
                "GPRMC,%s,A,%02d%07.4f,%c,%03d%07.4f,%c,0.0,0.0,%s,,,A",
                tbuf, latd, (alat - latd) * 60.0, ns,
                lond, (alon - lond) * 60.0, ew, dbuf);
    nmea_send (gga);
    nmea_send (rmc);
}

static void
position_report_cb (QmiClientLoc *client,
                    QmiIndicationLocPositionReportOutput *out,
                    gpointer user_data)
{
    QmiLocSessionStatus status = QMI_LOC_SESSION_STATUS_GENERAL_FAILURE;
    gdouble lat = 0.0, lon = 0.0;
    gfloat acc = 0.0f, alt = 0.0f;
    gboolean has_lat, has_lon, has_acc;

    qmi_indication_loc_position_report_output_get_session_status (out, &status, NULL);
    has_lat = qmi_indication_loc_position_report_output_get_latitude (out, &lat, NULL);
    has_lon = qmi_indication_loc_position_report_output_get_longitude (out, &lon, NULL);
    has_acc = qmi_indication_loc_position_report_output_get_horizontal_uncertainty_circular (out, &acc, NULL);
    qmi_indication_loc_position_report_output_get_altitude_from_sealevel (out, &alt, NULL);

    if (status == QMI_LOC_SESSION_STATUS_SUCCESS) {
        fixes++;
        if (has_lat && has_lon && nmea_fd >= 0)
            nmea_fix (lat, lon, alt, acc);
    }
    g_print ("POS status=%d lat=%s%.7f lon=%s%.7f acc=%s%.1f alt=%.1f\n",
             (int) status,
             has_lat ? "" : "?", lat,
             has_lon ? "" : "?", lon,
             has_acc ? "" : "?", acc, alt);
}

static void
start_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    if (!qmi_client_loc_start_finish (QMI_CLIENT_LOC (src), res, &error))
        return fail ("loc start", error);
    g_print ("START OK - engine running\n");
    if (seconds > 0)
        g_timeout_add_seconds (seconds, on_timeout, NULL);
}

static void
start_engine (void)
{
    QmiMessageLocStartInput *in = qmi_message_loc_start_input_new ();
    qmi_message_loc_start_input_set_session_id (in, 0, NULL);
    qmi_message_loc_start_input_set_fix_recurrence_type (
        in, QMI_LOC_FIX_RECURRENCE_TYPE_REQUEST_PERIODIC_FIXES, NULL);
    qmi_message_loc_start_input_set_intermediate_report_state (
        in, QMI_LOC_INTERMEDIATE_REPORT_STATE_DISABLE, NULL);
    qmi_message_loc_start_input_set_minimum_interval_between_position_reports (
        in, 1000, NULL);
    qmi_client_loc_start (loc, in, 10, NULL, start_ready, NULL);
    qmi_message_loc_start_input_unref (in);
}

static void
opmode_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    if (!qmi_client_loc_set_operation_mode_finish (QMI_CLIENT_LOC (src), res, &error)) {
        g_printerr ("WARN: set operation mode failed (non-fatal): %s\n",
                    error ? error->message : "?");
        g_clear_error (&error);
    } else
        g_print ("OPMODE OK (%d)\n", (int) opmode);
    start_engine ();
}

static void
set_opmode (void)
{
    QmiMessageLocSetOperationModeInput *in =
        qmi_message_loc_set_operation_mode_input_new ();
    qmi_message_loc_set_operation_mode_input_set_operation_mode (in, opmode, NULL);
    qmi_client_loc_set_operation_mode (loc, in, 10, NULL, opmode_ready, NULL);
    qmi_message_loc_set_operation_mode_input_unref (in);
}

static void
generic_ind_cb (QmiClientLoc *client, gpointer out, gpointer user_data)
{
    g_print ("INDIC: %s\n", (const gchar *) user_data);
}

static void
engine_state_cb (QmiClientLoc *client, QmiIndicationLocEngineStateOutput *out,
                 gpointer user_data)
{
    QmiLocEngineState state = 0;
    qmi_indication_loc_engine_state_output_get_engine_state (out, &state, NULL);
    g_print ("INDIC: engine-state=%d (0=off 1=on)\n", (int) state);
}

static guint sv_reports;

static void
sv_info_cb (QmiClientLoc *client, QmiIndicationLocGnssSvInfoOutput *out,
            gpointer user_data)
{
    GArray *list = NULL;
    gfloat max_snr = -1.0f;
    guint used = 0, i;
    guint sys_count[8] = { 0 };

    if (!qmi_indication_loc_gnss_sv_info_output_get_list (out, &list, NULL) || !list) {
        g_print ("INDIC: sv-info (no list)\n");
        return;
    }
    for (i = 0; i < list->len; i++) {
        QmiIndicationLocGnssSvInfoOutputListElement *e =
            &g_array_index (list, QmiIndicationLocGnssSvInfoOutputListElement, i);
        if (e->signal_to_noise_ratio_bhz > max_snr)
            max_snr = e->signal_to_noise_ratio_bhz;
        if (e->satellite_status == QMI_LOC_SATELLITE_STATUS_TRACKING)
            used++;
        if ((guint) e->system < 8)
            sys_count[e->system]++;
    }
    sv_reports++;
    if (sv_reports % 5 == 1)
        g_print ("INDIC: sv-info n=%u tracking=%u max_snr=%.1f sys gps=%u gal=%u sbas=%u bds=%u glo=%u\n",
                 list->len, used, max_snr,
                 sys_count[QMI_LOC_SYSTEM_GPS], sys_count[QMI_LOC_SYSTEM_GALILEO],
                 sys_count[QMI_LOC_SYSTEM_SBAS], sys_count[QMI_LOC_SYSTEM_COMPASS],
                 sys_count[QMI_LOC_SYSTEM_GLONASS]);
}

static void
set_opmode (void);

static void inject_part (void);

static void
inject_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    if (!qmi_client_loc_inject_predicted_orbits_data_finish (QMI_CLIENT_LOC (src), res, &error))
        g_printerr ("WARN: inject part %u failed: %s\n", xtra_part,
                    error ? error->message : "?");
    else
        g_print ("XTRA part %u/%u ok\n", xtra_part, xtra_parts);
    g_clear_error (&error);
    if (xtra_off < xtra->len)
        inject_part ();
    else
        set_opmode ();
}

static void
inject_part (void)
{
    guint len = xtra->len - xtra_off;
    QmiMessageLocInjectPredictedOrbitsDataInput *in;
    GArray *chunk;

    if (len > 900)
        len = 900;
    xtra_part++;
    chunk = g_array_new (FALSE, FALSE, 1);
    g_array_append_vals (chunk, xtra->data + xtra_off, len);
    in = qmi_message_loc_inject_predicted_orbits_data_input_new ();
    qmi_message_loc_inject_predicted_orbits_data_input_set_format_type (
        in, QMI_LOC_PREDICTED_ORBITS_DATA_FORMAT_XTRA, NULL);
    qmi_message_loc_inject_predicted_orbits_data_input_set_total_size (in, xtra->len, NULL);
    qmi_message_loc_inject_predicted_orbits_data_input_set_total_parts (in, xtra_parts, NULL);
    qmi_message_loc_inject_predicted_orbits_data_input_set_part_number (in, xtra_part, NULL);
    qmi_message_loc_inject_predicted_orbits_data_input_set_part_data (in, chunk, NULL);
    qmi_client_loc_inject_predicted_orbits_data (loc, in, 30, NULL, inject_ready, NULL);
    qmi_message_loc_inject_predicted_orbits_data_input_unref (in);
    g_array_unref (chunk);
    xtra_off += len;
}

static void
register_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    if (!qmi_client_loc_register_events_finish (QMI_CLIENT_LOC (src), res, &error))
        return fail ("loc register events", error);
    g_print ("REGISTER OK (client MHAL/AFW)\n");
    if (xtra) {
        xtra_off = 0;
        xtra_part = 0;
        xtra_parts = (guint16) ((xtra->len + 899) / 900);
        g_print ("injecting XTRA: %u bytes in %u parts\n", xtra->len, xtra_parts);
        inject_part ();
    } else
        set_opmode ();
}

static void
register_events (void);

static void
lock_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    if (!qmi_client_loc_set_engine_lock_finish (QMI_CLIENT_LOC (src), res, &error))
        g_printerr ("WARN: set engine lock failed: %s\n",
                    error ? error->message : "?");
    else
        g_print ("ENGINE LOCK none\n");
    g_clear_error (&error);
    register_events ();
}

static void
set_engine_lock (void)
{
    QmiMessageLocSetEngineLockInput *in = qmi_message_loc_set_engine_lock_input_new ();
    qmi_message_loc_set_engine_lock_input_set_lock_type (in, QMI_LOC_LOCK_TYPE_NONE, NULL);
    qmi_client_loc_set_engine_lock (loc, in, 10, NULL, lock_ready, NULL);
    qmi_message_loc_set_engine_lock_input_unref (in);
}

static void
register_events (void)
{
    QmiMessageLocRegisterEventsInput *in =
        qmi_message_loc_register_events_input_new ();
    guint64 mask = QMI_LOC_EVENT_REGISTRATION_FLAG_POSITION_REPORT |
                   QMI_LOC_EVENT_REGISTRATION_FLAG_NMEA |
                   QMI_LOC_EVENT_REGISTRATION_FLAG_INJECT_TIME_REQUEST |
                   QMI_LOC_EVENT_REGISTRATION_FLAG_INJECT_POSITION_REQUEST |
                   QMI_LOC_EVENT_REGISTRATION_FLAG_GNSS_SATELLITE_INFO |
                   QMI_LOC_EVENT_REGISTRATION_FLAG_ENGINE_STATE |
                   QMI_LOC_EVENT_REGISTRATION_FLAG_ENGINE_STATE;

    qmi_message_loc_register_events_input_set_event_registration_mask (in, mask, NULL);
    qmi_message_loc_register_events_input_set_client_string_id (in, "MHAL", NULL);
    qmi_message_loc_register_events_input_set_client_type (
        in, QMI_LOC_CLIENT_TYPE_AFW, NULL);
    qmi_client_loc_register_events (loc, in, 10, NULL, register_ready, NULL);
    qmi_message_loc_register_events_input_unref (in);
}

static void
client_allocated (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    QmiClient *client = qmi_device_allocate_client_finish (QMI_DEVICE (src), res, &error);
    if (!client)
        return fail ("allocate LOC client", error);
    loc = QMI_CLIENT_LOC (client);
    g_signal_connect (loc, "position-report", G_CALLBACK (position_report_cb), NULL);
    g_signal_connect (loc, "engine-state", G_CALLBACK (engine_state_cb), NULL);
    g_signal_connect (loc, "nmea", G_CALLBACK (generic_ind_cb), "nmea");
    g_signal_connect (loc, "gnss-sv-info", G_CALLBACK (sv_info_cb), NULL);
    g_signal_connect (loc, "inject-time-request", G_CALLBACK (generic_ind_cb), "inject-time-request");
    g_signal_connect (loc, "inject-position-request", G_CALLBACK (generic_ind_cb), "inject-position-request");
    g_print ("CLIENT OK (cid=%u)\n", qmi_client_get_cid (QMI_CLIENT (loc)));
    set_engine_lock ();
}

static void
device_open_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    if (!qmi_device_open_finish (QMI_DEVICE (src), res, &error))
        return fail ("open QMI device", error);
    g_print ("DEVICE OPEN OK\n");
    qmi_device_allocate_client (device, QMI_SERVICE_LOC, 0, 10, NULL,
                                client_allocated, NULL);
}

static void
device_new_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    device = qmi_device_new_from_node_finish (res, &error);
    if (!device)
        return fail ("create QMI device", error);
    g_print ("DEVICE OK\n");
    qmi_device_open (device, QMI_DEVICE_OPEN_FLAGS_NONE, 10, NULL,
                     device_open_ready, NULL);
}

static void
bus_ready (GObject *src, GAsyncResult *res, gpointer user_data)
{
    GError *error = NULL;
    QrtrBus *bus = qrtr_bus_new_finish (res, &error);
    QrtrNode *node;

    if (!bus)
        return fail ("create QRTR bus", error);
    node = qrtr_bus_peek_node (bus, 0);
    if (!node)
        return fail ("find QRTR node 0", NULL);
    g_print ("QRTR node 0 found\n");
    qmi_device_new_from_node (node, NULL, device_new_ready, NULL);
}

static gboolean
on_signal (gpointer user_data)
{
    g_print ("signal received, stopping\n");
    g_main_loop_quit (loop);
    return G_SOURCE_REMOVE;
}

int
main (int argc, char **argv)
{
    const char *xtra_path = "/var/lib/meizu-gnss/xtra3grc.bin";
    int i;

    seconds = 0;                                  /* 0 = run forever */
    opmode = QMI_LOC_OPERATION_MODE_STANDALONE;
    nmea_path = "/run/gnss-share.sock";

    for (i = 1; i < argc; i++) {
        if (g_str_has_prefix (argv[i], "--nmea="))
            nmea_path = argv[i] + 7;
        else if (g_str_has_prefix (argv[i], "--xtra="))
            xtra_path = argv[i] + 7;
        else if (g_str_has_prefix (argv[i], "--seconds="))
            seconds = (guint) atoi (argv[i] + 10);
        else if (g_str_has_prefix (argv[i], "--opmode="))
            opmode = (QmiLocOperationMode) atoi (argv[i] + 9);
    }

    if (xtra_path) {
        gchar *data = NULL;
        gsize len = 0;
        if (g_file_get_contents (xtra_path, &data, &len, NULL) && len) {
            xtra = g_array_new (FALSE, FALSE, 1);
            g_array_append_vals (xtra, data, len);
            g_free (data);
            g_print ("loaded XTRA %s (%zu bytes)\n", xtra_path, len);
        } else
            g_print ("no XTRA at %s (cold start)\n", xtra_path);
    }

    if (nmea_path)
        nmea_init (nmea_path);
    g_unix_signal_add (SIGTERM, on_signal, NULL);
    g_unix_signal_add (SIGINT, on_signal, NULL);
    loop = g_main_loop_new (NULL, FALSE);
    qrtr_bus_new (1000, NULL, bus_ready, NULL);
    g_main_loop_run (loop);
    if (loc) {
        QmiMessageLocStopInput *in = qmi_message_loc_stop_input_new ();
        qmi_message_loc_stop_input_set_session_id (in, 0, NULL);
        qmi_client_loc_stop (loc, in, 5, NULL, NULL, NULL);
        qmi_message_loc_stop_input_unref (in);
        qmi_device_release_client (device, QMI_CLIENT (loc), QMI_DEVICE_RELEASE_CLIENT_FLAGS_NONE, 5, NULL, NULL, NULL);
    }
    return (seconds > 0 && fixes == 0) ? 2 : 0;
}
