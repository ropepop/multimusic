#!/usr/bin/env python3
"""Run isolated macOS boundary checks with methods taken directly from MusicSession."""
from pathlib import Path
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import uuid

root = Path(__file__).resolve().parents[2]
output = Path(os.environ.get('MULTIMUSIC_NATIVE_CHECK_OUTPUT', root / 'build/opus-fix-verification/native'))
output.mkdir(parents=True, exist_ok=True)
session = (root / 'Multimusic/MusicSession.swift').read_text()
core = sorted((root / 'Multimusic/Core').glob('*.swift'))
configuration = root / 'Multimusic/AppConfiguration.swift'
ownership = root / 'Multimusic/SharedPlaybackOwnership.swift'
checkpoint = root / 'Multimusic/PlaybackCheckpoint.swift'

def body(name, strip_private=False, owner=session, indent=4):
    match = re.search('^' + ' ' * indent + r'(?:private )?(?:static )?(?:func|var|final class) ' + re.escape(name) + r'\b', owner, re.M)
    if not match:
        raise RuntimeError(f'Missing production method: {name}')
    closer = '\n' + ' ' * indent + '}'
    end = owner.index(closer, match.start()) + len(closer)
    source = owner[match.start():end]
    return source.replace('    private func ', '    func ', 1) if strip_private else source

catalog = core + [configuration, root / 'Multimusic/TestDiagnostics.swift', root / 'Multimusic/CatalogHTTPClient.swift', root / 'Multimusic/CatalogResolver.swift']
checks = [
    ('SharedPlaybackOwnership', core + [configuration, ownership], None, []),
    ('PlaybackCheckpoint', core + [checkpoint], None, []),
    ('RestoreSavedQueue', core + [checkpoint], 'RestoreSessionFixture', ['restore', 'updateQueueStatus']),
    ('MatchingRetry', core + [checkpoint], 'MatchingRetryFixture', ['retryMatching', 'retryableSkippedCount', 'retrySkipped', 'mayRetryResolution', 'scheduleMatchingResume', 'checkpoint', 'setCheckpoint', 'invalidateSelection']),
    ('SkipReasons', core + [checkpoint], 'SkipReasonsFixture', ['outcome'], True),
    ('TransportObservation', core + [checkpoint, configuration, ownership], 'TransportSessionFixture', ['Completion', 'serialized', 'replace', 'clearQueue', 'stageClear', 'appendTail', 'prepareNative', 'markNativeMutation', 'isCurrent', 'requireCurrent', 'observeTransport', 'acceptOwnedReading', 'confirmsNativeObservation', 'recentCompletion', 'canPlayContinuation', 'continuationReadingMatches']),
    ('CommandDedup', core, 'CommandDedupFixture', ['deduplicated']),
    ('DiagnosticSanitizer', [], None, []),
    ('WebsiteDiagnostics', core + [root / 'Multimusic/AppConfiguration.swift'], None, []),
    ('AppConfiguration', core + [root / 'Multimusic/AppConfiguration.swift'], None, []),
    ('ContinuationPage', [], 'PageFixture', ['attach', 'sourcePage', 'selectionPage', 'continuationPage', 'observeHistory']),
    ('AlbumBrowse', catalog, 'BrowseFixture', ['canWarmBrowsedAlbum', 'select']),
    ('PageSelection', core + [configuration, checkpoint, root / 'Multimusic/TestDiagnostics.swift'], 'PageSelectionFixture',
     ['selectFromPage', 'requestClear', 'deduplicated', 'valid']),
    ('CatalogHTTP', catalog, None, []),
    ('ContinuationMatching', catalog + [checkpoint, root / 'Tests/Native/GroupedQueueFixture.swift'], 'GroupedQueueFixture',
     ['accept', 'appendTail', 'checkpoint', 'setCheckpoint', 'reconcileInterruptedAppend'], True),
    ('LocalDiagnostics', core + [root / 'Multimusic/AppConfiguration.swift', root / 'Multimusic/TestDiagnostics.swift'], None, []),
]
for name, sources, fixture, methods, *extra in checks:
    strip_private = extra[0] if extra else False
    test = root / f'Tests/Native/{name}Checks.swift'
    if fixture:
        combined = output / f'{name}Bodies.swift'
        owner, indent = ((root / 'Multimusic/YouTubeMusicWebView.swift').read_text(), 8) if name == 'ContinuationPage' else (session, 4)
        supplement = ''
        if name == 'TransportObservation':
            # Exercise the actual Clear preflight and writer, stopping at its first system-player read.
            clear = body('finishClear').split('            let requestOwners =', 1)[0]
            assert 'journal.clearPending == true' in clear and 'await serialized(' in clear
            supplement = (root / 'Tests/Native/ResetAndAppendCases.swift').read_text() + '\nextension TransportSessionFixture {\n' + clear + """
            do { try markNativeMutation() } catch { return ownershipFailure(error) }
            nativeClearCalls += 1
            if reserved != nil {
                stageClear(requestID)
                do { try await persist() } catch { return storageFailure(error) }
            }
            return outcome()
        }
    }
}
"""
        if name == 'PageSelection':
            # The private selection path, where a page selection is admitted just before it takes over.
            start = session.index('    private func select(_ tracks: [SourceTrack], context: SourceContext?, commandID: String?,')
            end = session.index('\n    }', start) + len('\n    }')
            assert 'admission?.admits(clears: clearRequests)' in session[start:end]
            supplement = '\nextension PageSelectionFixture {\n' + session[start:end] + '\n}\n'
            # The web view's real selection bookkeeping and command deduplication, beside a coordinator fixture.
            page = (root / 'Multimusic/YouTubeMusicWebView.swift').read_text()
            supplement += '\nextension PageCoordinatorFixture {\n' + body('admission', False, page, 8) + '\n' + body('perform', False, page, 8) + '\n}\n'
        combined.write_text(test.read_text() + supplement + '\nextension ' + fixture + ' {\n' + '\n'.join(body(method, strip_private, owner, indent) for method in methods) + '\n}\n')
        test = combined
    if name == 'DiagnosticSanitizer':
        diagnostics = (root / 'Multimusic/TestDiagnostics.swift').read_text()
        start = diagnostics.index('    private static let allowedEvents:')
        end = diagnostics.index('\n}\n\nprivate enum DiagnosticsHTTPError', start)
        combined = output / f'{name}Bodies.swift'
        combined.write_text('import Foundation\nprivate enum DiagnosticSanitizer {\n' + diagnostics[start:end] + '\n}\n' + test.read_text())
        test = combined
    binary = output / name
    command = ['xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library', *map(str, sources), str(test), '-o', str(binary)]
    print('+ ' + ' '.join(command), flush=True)
    subprocess.run(command, cwd=root, check=True)
    if name in ('CatalogHTTP', 'ContinuationMatching', 'LocalDiagnostics', 'AlbumBrowse'):
        with tempfile.TemporaryDirectory(prefix='multimusic-local-diagnostics-') as home:
            bundle = Path(home) / 'DiagnosticsChecks.app' / 'Contents'
            (bundle / 'MacOS').mkdir(parents=True)
            executable = bundle / 'MacOS' / name
            shutil.copy2(binary, executable)
            (bundle / 'Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'org.multimusic.app.checks.' + uuid.uuid4().hex,
                'CFBundleExecutable': name, 'CFBundlePackageType': 'APPL'}))
            cases = [[], ['--retry-after-503'], ['--retry-after-legacy-date'], ['--legacy-cache-date'], ['--foreground-embargo']] if name == 'CatalogHTTP' else [[]]
            for case in cases:
                if case: print('Checking', *case, flush=True)
                subprocess.run(['/usr/bin/sandbox-exec', '-p', '(version 1)(allow default)(deny network*)', str(executable), *case], cwd=root, env=dict(os.environ, CFFIXED_USER_HOME=home), check=True)
            if name == 'CatalogHTTP':
                subprocess.run(['python3', str(root / 'Tests/Native/cache_storage_check.py'), str(executable)], cwd=root,
                               env=dict(os.environ, CFFIXED_USER_HOME=home), check=True)
    else:
        args = [str(root / 'Multimusic/Resources/Continuation.js')] if name == 'ContinuationPage' else []
        subprocess.run([str(binary), *args], cwd=root, check=True)
print(f'All {len(checks)} native boundary check programs passed.', flush=True)
