// Moderator key: asked once and kept in this browser. Viewers never need it.
async function modFetch(url, init = {}) {
  for (let attempt = 0; attempt < 2; attempt++) {
    if (attempt || !localStorage.getItem('tenis-key')) {
      const k = prompt(attempt ? 'Clave incorrecta. Clave de moderador:' : 'Clave de moderador:');
      if (!k) throw new Error('Hace falta la clave de moderador');
      localStorage.setItem('tenis-key', k.trim());
    }
    const r = await fetch(url, {...init, headers: {...init.headers, 'X-Key': localStorage.getItem('tenis-key')}});
    if (r.status !== 401) return r;
  }
  localStorage.removeItem('tenis-key');
  throw new Error('Clave de moderador incorrecta');
}
const isModerator = () => !!localStorage.getItem('tenis-key');
