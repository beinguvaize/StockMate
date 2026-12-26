import React, { createContext, useContext, useState, useCallback, useEffect, useRef } from 'react';

const NotificationContext = createContext();

export const useNotifications = () => useContext(NotificationContext);

export const NotificationProvider = ({ children }) => {
  const [notifications, setNotifications] = useState([]);
  const seq = useRef(0);
  const timers = useRef(new Set());
  const gone = useRef(false);
  // A notice does not outlive its provider: no timer is left to change what is not there.
  useEffect(() => {
    const running = timers.current;
    gone.current = false;
    return () => { gone.current = true; running.forEach(clearTimeout); running.clear(); };
  }, []);

  const addNotification = useCallback((message, type = 'info', duration = 5000) => {
    const id = Date.now() * 1000 + (seq.current++ % 1000);
    setNotifications(prev => [...prev, { id, message, type }]);

    if (duration > 0 && !gone.current) {
      const timer = setTimeout(() => {
        timers.current.delete(timer);
        setNotifications(prev => prev.filter(n => n.id !== id));
      }, duration);
      timers.current.add(timer);
    }
    return id;   // for removeNotification
  }, []);

  const removeNotification = useCallback((id) => {
    setNotifications(prev => prev.filter(n => n.id !== id));
  }, []);

  return (
    <NotificationContext.Provider value={{ notifications, addNotification, removeNotification }}>
      {children}
    </NotificationContext.Provider>
  );
};
