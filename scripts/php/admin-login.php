<?php
// localhost-wp: one-click login to WP admin from the dashboard.
// Loaded by localhost-wp.php unless config\admin-login.txt says "off".
//
// The dashboard writes a one-time code to config\login-codes\<code>.json:
// {"site":"<folder>","user":"<login or empty>","expires":<unix time>} and opens
// http://<site>/?localhost-wp-login=<code>. Once WordPress has loaded, this
// checks the code: it must exist, be for this site, and not have expired. The
// file is deleted as it is read, so a code works once. A good code logs in as
// that user (or the site's first administrator) and goes to wp-admin; anything
// else is ignored and the page loads as usual. No plugin, nothing in the
// site's files or database: it sets WordPress's own login cookie.

if (PHP_SAPI === 'cli' || !isset($_GET['localhost-wp-login'])) {
    return;
}
$localhost_wp_code = (string) $_GET['localhost-wp-login'];
$localhost_wp_root = isset($_SERVER['DOCUMENT_ROOT']) ? (string) $_SERVER['DOCUMENT_ROOT'] : '';
if (!preg_match('/^[a-f0-9]{32}$/', $localhost_wp_code)
    || !preg_match('~[\\\\/]sites[\\\\/]([A-Za-z0-9_-]+)[\\\\/]public[\\\\/]?$~', $localhost_wp_root, $localhost_wp_m)) {
    return;
}
$localhost_wp_login_site = $localhost_wp_m[1];

// WordPress is not loaded yet, so the hook goes into $wp_filter directly (as the catchers do).
// 'init' runs after plugins and pluggable functions are loaded, before any output.
$GLOBALS['wp_filter']['init'][-1000][] = array(
    'function' => static function () use ($localhost_wp_code, $localhost_wp_login_site) {
        $file = dirname(__DIR__, 2) . DIRECTORY_SEPARATOR . 'config' . DIRECTORY_SEPARATOR . 'login-codes' . DIRECTORY_SEPARATOR . $localhost_wp_code . '.json';
        if (!is_file($file)) {
            return;
        }
        $data = json_decode((string) @file_get_contents($file), true);
        @unlink($file);   // one use, whatever happens next
        if (!is_array($data) || ($data['site'] ?? '') !== $localhost_wp_login_site || (int) ($data['expires'] ?? 0) < time()) {
            return;
        }
        $user = null;
        if (!empty($data['user'])) {
            $user = get_user_by('login', (string) $data['user']);
        }
        if (!$user) {
            $admins = get_users(array('role' => 'administrator', 'orderby' => 'ID', 'order' => 'ASC', 'number' => 1));
            $user = $admins ? $admins[0] : null;
        }
        if (!$user || !user_can($user, 'manage_options')) {
            return;
        }
        wp_set_current_user($user->ID);
        wp_set_auth_cookie($user->ID, false);
        wp_safe_redirect(admin_url());
        exit;
    },
    'accepted_args' => 0,
);
unset($localhost_wp_code, $localhost_wp_root, $localhost_wp_m, $localhost_wp_login_site);
