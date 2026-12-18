# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

plan skip_all => 'terminal EOF input is not supported by this test on Windows'
  if $windows_os;
plan skip_all => 'IO::Pty is needed to run this test'
  unless eval { require IO::Pty; 1 };

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->start;
$node->safe_psql('postgres', 'CREATE TABLE step_log (id int)');

my $multiline = $node->basedir . '/multiline.sql';
append_to_file($multiline,
	"INSERT INTO step_log VALUES (1);\nINSERT INTO step_log VALUES (2);\n");
my $send_query = $node->basedir . '/send_query.sql';
append_to_file($send_query,
		"INSERT INTO step_log VALUES (1) \\g \\set eof_marker changed\n"
	  . "INSERT INTO step_log VALUES (2);\n");

my $confirm = qr/return to cancel[^\r\n]*\r?\n/;
my $ready = qr/ready> /;

for my $with_readline (0, 1)
{
	next
	  if $with_readline
	  && ((!defined($ENV{with_readline}) || $ENV{with_readline} ne 'yes')
		|| defined($ENV{SKIP_READLINE_TESTS}));

	my $mode = $with_readline ? 'with readline' : 'without readline';
	my @psql_params = (
		'--pset' => 'pager=off',
		'--set' => 'PROMPT1=ready> ',
		$with_readline ? () : ('-n'));
	my $h = $node->interactive_psql('postgres', extra_params => \@psql_params);
	$h->set_query_timer_restart();

	# Wait for psql to be idle at the prompt, so that the output of each
	# test below is predictable.
	$h->query_until(qr/synced\r\nready> /, "\\echo synced\n");

	# Ctrl-D at the confirmation of a query in a script.  The query should
	# not be executed, and the script should be stopped.  The query can be
	# sent by a semicolon or by \g.
	for my $case ([ 'semicolon', $multiline ], [ '\\g', $send_query ])
	{
		my ($name, $script) = @$case;
		$node->safe_psql('postgres', 'TRUNCATE step_log');
		$h->query_until(
			qr/eof-setup\r?\nready> /,
			"\\set SINGLESTEP on\n\\set eof_marker unchanged\n\\echo eof-setup\n"
		);
		$h->query_until($confirm, "\\i $script\n");
		$h->query_until($ready, "\004");
		is( $node->safe_psql('postgres', 'SELECT count(*) FROM step_log'),
			'0',
			"$mode: Ctrl-D does not execute SQL: query sent by $name");
		like(
			$h->query_until($ready, "\\echo :eof_marker\n"),
			qr/\r?\nunchanged\r?\n/,
			"$mode: Ctrl-D does not execute the rest of the script: query sent by $name");
	}

	# A later script must still wait for confirmation before each query.
	$h->query_until($confirm, "\\i $multiline\n");
	$h->query_until($confirm, "\n");
	$h->query_until($ready, "\n");
	is( $node->safe_psql(
			'postgres', 'SELECT array_agg(id ORDER BY id) FROM step_log'),
		'{1,2}',
		"$mode: a later script accepts confirmation for each query");

	# Unlike Ctrl-D, x skips just one query, not the rest of the script.
	$node->safe_psql('postgres', 'TRUNCATE step_log');
	$h->query_until($confirm, "\\i $multiline\n");
	$h->query_until($confirm, "x\n");
	$h->query_until($ready, "\n");
	is($node->safe_psql('postgres', 'SELECT id FROM step_log'),
		'2', "$mode: x still skips only the current query");

	# An invalid response is reported, and the confirmation is asked again.
	$node->safe_psql('postgres', 'TRUNCATE step_log');
	$h->query_until($confirm, "\\i $multiline\n");
	like(
		$h->query_until(qr/return to cancel\r?\n/, "foo\n"),
		qr/invalid response "foo": press return to proceed/,
		"$mode: invalid response is reported");
	$h->query_until($confirm, "\n");
	$h->query_until($ready, "x\n");
	is($node->safe_psql('postgres', 'SELECT id FROM step_log'),
		'1', "$mode: query is executed after an invalid response");

	# The same cancellation must work for SQL entered interactively.
	$node->safe_psql('postgres', 'TRUNCATE step_log');
	$h->query_until($confirm,
		"INSERT INTO step_log VALUES (5); INSERT INTO step_log VALUES (6);\n"
	);
	$h->query_until($ready, "\004");
	is($node->safe_psql('postgres', 'SELECT count(*) FROM step_log'),
		'0', "$mode: Ctrl-D cancels the rest of an interactive SQL line");
	$h->query_until($confirm, "SELECT 777;\n");
	like($h->query_until($ready, "\n"),
		qr/\r?\n777\r?\n/, "$mode: the interactive session remains usable");

	ok($h->quit, "$mode: psql exits normally");

	# EOF while reading a command must still end the interactive session.
	my $exit_session =
	  $node->interactive_psql('postgres', extra_params => \@psql_params);
	$exit_session->set_query_timer_restart();
	$exit_session->query_until(qr/synced\r\nready> /, "\\echo synced\n");
	$exit_session->{stdin} .= "\004";
	ok($exit_session->{run}->finish,
		"$mode: Ctrl-D at the command prompt still exits psql");
}

$node->stop;
done_testing();
