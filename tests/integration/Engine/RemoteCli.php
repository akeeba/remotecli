<?php
/*
 * @package    AkeebaRemoteCLI
 * @copyright  Copyright (c)2008-2026 Nicholas K. Dionysopoulos / Akeeba Ltd
 * @license    GNU General Public License version 3, or later
 */

namespace Akeeba\RemoteCLI\Tests\Integration\Engine;

use RuntimeException;

/**
 * Runs Akeeba Remote CLI in the disposable container and reports what the shell saw.
 *
 * The software under test is a command line program, so this is its observation point: the arguments in, and the exit
 * code, standard output and standard error out. Nothing is loaded in-process, which is what lets the suite run the
 * tool under a PHP version the test runner is not itself using.
 *
 * @since 3.2.0
 */
class RemoteCli
{
	/**
	 * @param   string[]  $compose   The `docker compose` command line, up to the subcommand
	 * @param   string    $service   The service to run Remote CLI in
	 * @param   int       $deadline  Seconds after which a `docker compose exec` counts as hung
	 */
	public function __construct(private array $compose, private string $service, private int $deadline = 60) {}

	/**
	 * Runs Remote CLI with these arguments.
	 *
	 * @param   string[]  $arguments  The command line, without the `php remote.php` part
	 * @param   array     $env        Environment variables to set for this run
	 *
	 * @return  CliResult
	 */
	public function run(array $arguments, array $env = []): CliResult
	{
		$inner = [];

		foreach ($env as $name => $value)
		{
			$inner[] = sprintf('%s=%s', $name, escapeshellarg((string) $value));
		}

		$inner[] = 'php';
		$inner[] = '/app/remotecli/remote.php';

		foreach ($arguments as $argument)
		{
			$inner[] = escapeshellarg($argument);
		}

		return $this->exec(['sh', '-c', implode(' ', $inner)], $arguments);
	}

	/**
	 * Runs a plain shell command in the container, for arranging and inspecting the filesystem around a run.
	 */
	public function shell(string $command): CliResult
	{
		return $this->exec(['sh', '-c', $command], [$command]);
	}

	/**
	 * Writes a file inside the container.
	 *
	 * Used for the configuration file tests, which need a ~/.akeebaremotecli that cannot be the one on the host.
	 */
	public function writeFile(string $path, string $contents): void
	{
		$result = $this->exec(
			['sh', '-c', sprintf('mkdir -p %s && cat > %s', escapeshellarg(dirname($path)), escapeshellarg($path))],
			['write ' . $path],
			$contents
		);

		if ($result->exitCode !== 0)
		{
			throw new RuntimeException('Could not write ' . $path . ': ' . $result->describe());
		}
	}

	/**
	 * The PHP version Remote CLI is running under, as the container reports it.
	 */
	public function phpVersion(): string
	{
		return trim($this->exec(['php', '-r', 'echo PHP_VERSION;'], ['php -v'])->stdout);
	}

	/**
	 * Runs something in the container.
	 *
	 * @param   string[]      $inContainer  The command to run
	 * @param   array         $described    What to show in a failure message
	 * @param   string|null   $stdin        Anything to feed the command on standard input
	 */
	private function exec(array $inContainer, array $described, ?string $stdin = null): CliResult
	{
		// -T because there is no terminal here, and PHPUnit's output is not one either.
		$command = array_merge($this->compose, ['exec', '-T', $this->service], $inContainer);

		$descriptors = [
			0 => ['pipe', 'r'],
			1 => ['pipe', 'w'],
			2 => ['pipe', 'w'],
		];

		$process = proc_open($command, $descriptors, $pipes);

		if (!is_resource($process))
		{
			throw new RuntimeException('Could not run ' . implode(' ', $command));
		}

		if ($stdin !== null)
		{
			fwrite($pipes[0], $stdin);
		}

		fclose($pipes[0]);

		$output = [1 => '', 2 => ''];

		// `docker compose exec` sometimes never returns. Waiting for it without a limit hangs the whole run.
		if (!$this->drain($pipes, $output, $this->deadline))
		{
			$report = $this->abort($process, $pipes, $output, $command);

			throw new RuntimeException(
				sprintf(
					'`docker compose exec` did not return within %d seconds while running: %s. Details in %s',
					$this->deadline,
					implode(' ', $described),
					$report
				)
			);
		}

		fclose($pipes[1]);
		fclose($pipes[2]);

		$exitCode = proc_close($process);
		[1 => $stdout, 2 => $stderr] = $output;

		return new CliResult($described, $exitCode, $stdout, $stderr);
	}

	/**
	 * Reads standard output and standard error, together, until both are closed or the time is up.
	 *
	 * @return  bool  False if the time ran out with a stream still open
	 */
	private function drain(array $pipes, array &$output, int $seconds): bool
	{
		$open  = [1 => $pipes[1], 2 => $pipes[2]];
		$until = microtime(true) + $seconds;

		while ($open !== [])
		{
			$left = $until - microtime(true);

			if ($left <= 0)
			{
				return false;
			}

			$read   = $open;
			$write  = null;
			$except = null;

			if (stream_select($read, $write, $except, (int) $left, (int) (fmod($left, 1) * 1000000)) === false)
			{
				throw new RuntimeException('Could not wait for the output of docker compose exec.');
			}

			foreach ($read as $stream)
			{
				$index = array_search($stream, $open, true);
				$chunk = (string) fread($stream, 65536);

				$output[$index] .= $chunk;

				if ($chunk === '' && feof($stream))
				{
					unset($open[$index]);
				}
			}
		}

		return true;
	}

	/**
	 * Records what a hung `docker compose exec` was doing, then kills it.
	 *
	 * The report goes next to the other reports, which run.sh brings back from a remote E2E host.
	 *
	 * @param   resource  $process
	 *
	 * @return  string  The path of the report
	 */
	private function abort($process, array $pipes, array $output, array $command): string
	{
		$pid = (int) proc_get_status($process)['pid'];

		// Compose is a plugin: `docker` runs it as a child process, which is the one to inspect and kill.
		$children = array_filter(array_map('intval', explode("\n", (string) shell_exec('pgrep -P ' . $pid))));
		$inside   = (string) shell_exec(
			implode(' ', array_map('escapeshellarg', array_merge($this->compose, ['top', $this->service])))
			. ' 2>&1 </dev/null'
		);

		// A Go program answers SIGQUIT by printing the stack of every goroutine to standard error, and exiting.
		foreach ($children ?: [$pid] as $target)
		{
			shell_exec('kill -QUIT ' . $target . ' 2>&1');
		}

		$this->drain($pipes, $output, 5);

		foreach (array_merge($children, [$pid]) as $target)
		{
			shell_exec('kill -KILL ' . $target . ' 2>&1');
		}

		fclose($pipes[1]);
		fclose($pipes[2]);
		proc_close($process);

		$directory = dirname(__DIR__) . '/reports';
		$report    = sprintf('%s/hung-exec-%s-%d.log', $directory, gmdate('Ymd-His'), $pid);

		if (!is_dir($directory))
		{
			mkdir($directory, 0777, true);
		}

		file_put_contents(
			$report,
			sprintf(
				"Command: %s\n\n--- Processes in the container\n%s\n--- stdout\n%s\n--- stderr\n%s",
				implode(' ', $command),
				$inside,
				$output[1],
				$output[2]
			)
		);

		return $report;
	}
}
