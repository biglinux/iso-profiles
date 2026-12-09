# SPDX-License-Identifier: GPL-2.0-or-later

use Mojo::Base 'basetest';
use testapi;
use installed_system;

sub test_flags {
    return {fatal => 1};
}

sub run {
    # assert_greeter waits for the theme's journal marker, which comes before
    # the greeter has the keyboard, and then for the keyboard; the serial
    # console answers without knowing what the theme looks like. The
    # screenshot is kept only as evidence in the job, never as the condition:
    # the greeter's look and language are free to change between builds.
    installed_system->assert_greeter;
    save_screenshot;

    type_password(installed_system->test_password);
    send_key 'ret';
    installed_system->assert_desktop;
    record_info 'Coverage boundary', 'Plasma Login keyboard login is functional evidence, not reader certification';
}

1;
