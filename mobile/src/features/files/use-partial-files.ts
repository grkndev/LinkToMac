import { useCallback, useEffect, useState } from 'react';
import { ToastAndroid } from 'react-native';

import SelfAdb, { type PartialFile } from '@/features/selfadb/client';

/** A folder of small files changes the list twice per file; one look after the burst is enough. */
const REFRESH_DELAY_MS = 300;

/**
 * Files from the Mac that stopped part way ("Incomplete" on the Files screen). Native owns the list; `onPartialFiles` only says that it may
 * have changed. Empty on an APK without the call (this JS can arrive over the air on an older one).
 */
export function usePartialFiles() {
  const [partials, setPartials] = useState<PartialFile[]>([]);

  useEffect(() => {
    if (typeof SelfAdb.getPartialFiles !== 'function') return;
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | null = null;
    const refresh = () => {
      timer = null;
      SelfAdb.getPartialFiles()
        .then((list) => {
          if (!cancelled) setPartials(list);
        })
        .catch(() => {});
    };
    refresh();
    const sub = SelfAdb.addListener('onPartialFiles', () => {
      timer ??= setTimeout(refresh, REFRESH_DELAY_MS);
    });
    return () => {
      cancelled = true;
      if (timer) clearTimeout(timer);
      sub.remove();
    };
  }, []);

  const remove = useCallback((file: PartialFile) => {
    SelfAdb.clearPartialFile(file.id)
      .then((ok) => {
        if (ok) setPartials((prev) => prev.filter((p) => p.id !== file.id));
        else ToastAndroid.show("That file is arriving right now", ToastAndroid.SHORT);
      })
      .catch(() => {});
  }, []);

  return { partials, remove };
}
