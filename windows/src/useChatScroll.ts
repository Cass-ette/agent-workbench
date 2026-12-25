import { useLayoutEffect, useRef, useState, type UIEvent } from 'react';

export function useChatScroll(active: boolean, thread: string | undefined, revision: unknown) {
  const scroll = useRef<HTMLDivElement>(null);
  const position = useRef<{ thread?: string; top?: number }>({});
  const [following, setFollowing] = useState(true);
  useLayoutEffect(() => {
    const el = scroll.current;
    if (!active || !thread || !el) return;
    if (position.current.thread !== thread) {
      position.current = { thread };
      setFollowing(true);
    }
    el.scrollTop = position.current.top ?? el.scrollHeight;
  }, [active, thread, revision, following]);

  function onScroll({ currentTarget: el }: UIEvent<HTMLDivElement>) {
    if (!active || !thread || !el.clientHeight || el.scrollHeight <= el.clientHeight) return;
    const latest = el.scrollHeight - el.clientHeight - el.scrollTop < 40;
    position.current = { thread, top: latest ? undefined : el.scrollTop };
    setFollowing(latest);
  }
  function followLatest() {
    position.current = { thread };
    setFollowing(true);
    if (scroll.current) scroll.current.scrollTop = scroll.current.scrollHeight;
  }
  return { scroll, following, followLatest, onScroll };
}
