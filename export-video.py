#!/usr/bin/env python3
import argparse
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time


NATIVE = Path(__file__).resolve().parent / 'build/HTMLVideo.app/Contents/MacOS/HTMLVideo'


def wait_for_workers(workers):
    pending = workers.copy()
    while pending:
        for process, log in pending[:]:
            status = process.poll()
            if status is None:
                continue
            if status:
                tail = '\n'.join(log.read_text(errors='replace').splitlines()[-10:])
                raise RuntimeError(f'{log.stem} exited with status {status}\n{tail}')
            pending.remove((process, log))
        if pending:
            time.sleep(0.025)


def render_parallel(page, output, frames, count, ffmpeg, resolution, begin_frame):
    with tempfile.TemporaryDirectory(prefix='.html-video-', dir=output.parent) as directory:
        temp = Path(directory)
        workers = []
        names = []
        worker_env = dict(os.environ, HTMLVIDEO_WORKER_STATS='1')
        try:
            for i in range(count):
                first, end = i * frames // count, (i + 1) * frames // count
                name = f'part-{i}'
                names.append(f'{name}.mp4')
                log = temp / f'{name}.log'
                with log.open('w') as stream:
                    process = subprocess.Popen(
                        [NATIVE, page, temp / names[-1], str(end - first), str(first), resolution, begin_frame],
                        stdout=stream, stderr=subprocess.STDOUT, start_new_session=True, env=worker_env,
                    )
                workers.append((process, log))
            wait_for_workers(workers)
        finally:
            active = [process for process, _ in workers if process.poll() is None]
            for process in active:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
            for process in active:
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait()

        stats = [tuple(map(int, line.split(',')[1:])) for _, log in workers
                 for line in log.read_text(errors='replace').splitlines() if line.startswith('capture_stats,')]
        if len(stats) != count:
            raise RuntimeError('Missing worker capture stats; rebuild with ./build.sh')
        (temp / 'parts.txt').write_text(''.join(f"file '{name}'\n" for name in names))
        subprocess.run(
            [ffmpeg, '-nostdin', '-v', 'error', '-f', 'concat', '-i', 'parts.txt',
             '-map', '0:v:0', '-c', 'copy', '-movflags', '+faststart', 'joined.mp4'],
            cwd=temp, check=True,
        )
        os.link(temp / 'joined.mp4', output)
        return tuple(map(sum, zip(*stats)))


def main():
    parser = argparse.ArgumentParser(description='Export a seekable HTML page to H.264 MP4.')
    parser.add_argument('html', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--frames', type=int, default=150)
    parser.add_argument('--workers', type=int, default=1)
    parser.add_argument('--resolution', choices=('1080p', '4k'), default='1080p')
    parser.add_argument('--begin-frame', choices=('auto', 'external'), default='auto')
    args = parser.parse_args()
    if not 1 <= args.frames <= 60000:
        parser.error('--frames must be in 1..60000')
    if not 1 <= args.workers <= min(8, args.frames):
        parser.error('--workers must be in 1..8 and no greater than the frame count')
    if not args.html.is_file():
        parser.error('input HTML must exist')
    page, output = args.html.resolve(), args.output.absolute()
    if output.suffix.lower() != '.mp4' or not output.parent.is_dir() or os.path.lexists(output):
        parser.error('output must be a new .mp4 file in an existing directory')
    if not os.access(NATIVE, os.X_OK):
        parser.error('native exporter not found; run ./build.sh first')
    if args.workers == 1:
        os.execv(NATIVE, [NATIVE, page, output, str(args.frames), '0', args.resolution, args.begin_frame])
    if os.environ.get('HTMLVIDEO_TRACE'):
        parser.error('HTMLVIDEO_TRACE requires --workers 1')
    ffmpeg = shutil.which('ffmpeg')
    if ffmpeg is None:
        parser.error('ffmpeg is required for multi-worker export')
    start = time.monotonic()
    try:
        conversions, retries = render_parallel(page, output, args.frames, args.workers, ffmpeg,
                                                args.resolution, args.begin_frame)
    except KeyboardInterrupt:
        return 130
    except (OSError, RuntimeError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f'{exc}\n')
    retry_note = f'; {retries} external BeginFrame retries' if args.begin_frame == 'external' else ''
    print(f'{args.frames} frames, {args.workers} workers, {time.monotonic() - start:.2f} s; '
          f'{conversions} IOSurface conversions{retry_note}\n{output}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
