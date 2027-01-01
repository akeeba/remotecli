<?php
/*
 * @package    AkeebaRemoteCLI
 * @copyright  Copyright (c)2008-2027 Nicholas K. Dionysopoulos / Akeeba Ltd
 * @license    GNU General Public License version 3, or later
 */

/**
 * What the container's healthcheck asks for.
 *
 * It answers OK only once the fixture's state exists, so a healthy container is one whose state directory Apache can
 * actually write to. It never resets state which is already there; the tests do that themselves through control.php.
 */
require_once __DIR__ . '/_fixture/api.php';

header('Content-Type: text/plain');

fixture_state();

echo is_file(FIXTURE_STATE_FILE) ? 'OK' : 'NOT READY';
