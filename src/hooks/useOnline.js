import { useEffect, useState } from 'react';

/** navigator.onLine, kept up to date. True where the browser does not say. */
export default function useOnline() {
  const read = () => (typeof navigator === 'undefined' || navigator.onLine !== false);
  const [online, setOnline] = useState(read);
  useEffect(() => {
    const on = () => setOnline(read());
    window.addEventListener('online', on);
    window.addEventListener('offline', on);
    return () => { window.removeEventListener('online', on); window.removeEventListener('offline', on); };
  }, []);
  return online;
}
