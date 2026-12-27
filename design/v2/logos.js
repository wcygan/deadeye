/* ==========================================================================
   Deadeye v2 Prototype — Real Map Logos & Pro Team Logos Registry
   Follows normalized team lookup (`plain(name)` -> slug.webp)
   with crisp initials fallback for unrecognized amateur stacks.
   ========================================================================== */

window.DEADEYE_LOGOS = (function () {
  const MAPS = {
    dust2:    { name: 'Dust II',     src: 'assets/maps/dust2.webp' },
    mirage:   { name: 'Mirage',      src: 'assets/maps/mirage.webp' },
    nuke:     { name: 'Nuke',        src: 'assets/maps/nuke.webp' },
    inferno:  { name: 'Inferno',     src: 'assets/maps/inferno.webp' },
    ancient:  { name: 'Ancient',     src: 'assets/maps/ancient.webp' },
    anubis:   { name: 'Anubis',      src: 'assets/maps/anubis.webp' },
    overpass: { name: 'Overpass',    src: 'assets/maps/overpass.webp' },
    train:    { name: 'Train',       src: 'assets/maps/train.webp' },
    vertigo:  { name: 'Vertigo',     src: 'assets/maps/vertigo.webp' },
    cache:    { name: 'Cache',       src: 'assets/maps/cache.webp' },
    cbble:    { name: 'Cobblestone', src: 'assets/maps/cbble.webp' }
  };

  const TEAMS = {
    'The One':                'assets/teams/the-one.webp',
    'MOUZ':                   'assets/teams/mouz.webp',
    'Team Vitality':          'assets/teams/team-vitality.webp',
    'Natus Vincere':          'assets/teams/natus-vincere.webp',
    'Team Spirit':            'assets/teams/team-spirit.webp',
    'FaZe Clan':              'assets/teams/faze.webp',
    'The MongolZ':            'assets/teams/the-mongolz.webp',
    'Team Falcons':           'assets/teams/team-falcons.webp',
    'G2 Esports':             'assets/teams/g2.webp',
    'Eternal Fire':           'assets/teams/eternal-fire.webp',
    'HEROIC':                 'assets/teams/heroic.webp',
    'Astralis':               'assets/teams/astralis.webp',
    'FURIA Esports':          'assets/teams/furia.webp',
    'Team Liquid':            'assets/teams/team-liquid.webp'
  };

  const ALIASES = {
    'theone': 'The One',
    'mouz': 'MOUZ',
    'mousesports': 'MOUZ',
    'vitality': 'Team Vitality',
    'teamvitality': 'Team Vitality',
    'navi': 'Natus Vincere',
    'natusvincere': 'Natus Vincere',
    'spirit': 'Team Spirit',
    'teamspirit': 'Team Spirit',
    'teamspiritacademy': 'Team Spirit',
    'faze': 'FaZe Clan',
    'fazeclan': 'FaZe Clan',
    'fazeclaninternational': 'FaZe Clan',
    'themongolz': 'The MongolZ',
    'mongolz': 'The MongolZ',
    'falcons': 'Team Falcons',
    'teamfalcons': 'Team Falcons',
    'g2': 'G2 Esports',
    'g2esports': 'G2 Esports',
    'eternalfire': 'Eternal Fire',
    'heroic': 'HEROIC',
    'astralis': 'Astralis',
    'furia': 'FURIA Esports',
    'furiaesports': 'FURIA Esports',
    'liquid': 'Team Liquid',
    'teamliquid': 'Team Liquid'
  };

  function plain(name) {
    return (name || '').toLowerCase().replace(/[^a-z0-9]/g, '');
  }

  function resolveTeamSrc(name) {
    if (TEAMS[name]) return TEAMS[name];
    const canonical = ALIASES[plain(name)];
    return canonical ? TEAMS[canonical] : null;
  }

  function initials(name) {
    const words = (name || 'TM').split(/[^a-zA-Z0-9]+/).filter(Boolean);
    if (words.length >= 2) return (words[0][0] + words[1][0]).toUpperCase();
    return (name || 'TM').slice(0, 2).toUpperCase();
  }

  function mapLogo(key, size = 34) {
    const norm = (key || 'dust2').replace(/^de_|^cs_/, '');
    const m = MAPS[norm] || MAPS.dust2;
    return `<span class="map-crest" style="width:${size}px;height:${size}px;" title="${m.name}"><img src="${m.src}" alt="${m.name}" draggable="false"></span>`;
  }

  function teamLogo(name, size = 20) {
    const src = resolveTeamSrc(name);
    if (src) {
      return `<span class="team-logo" style="width:${size}px;height:${size}px;" title="${name}"><img src="${src}" alt="${name}" draggable="false"></span>`;
    }
    return `<span class="team-logo team-logo-fallback" style="width:${size}px;height:${size}px;" title="${name}">${initials(name)}</span>`;
  }

  const PLAYERS = {
    'Ax1Le':      { bg1: '#1E3A5F', bg2: '#0F1C2E', ring: '#6CB6FF', jersey: '#2B6CB0', hair: '#3B2818', skin: '#EBC2A4', tag: 'AX' },
    'nafany':     { bg1: '#1A365D', bg2: '#0D1B2A', ring: '#63B3ED', jersey: '#3182CE', hair: '#2D2016', skin: '#F0CBB0', tag: 'NF' },
    'ArtFr0st':   { bg1: '#234E52', bg2: '#0F2528', ring: '#4FD1C5', jersey: '#2C7A7B', hair: '#5A4028', skin: '#F2D0B8', tag: 'AF' },
    'fame':       { bg1: '#2A4365', bg2: '#122036', ring: '#90CDF4', jersey: '#4299E1', hair: '#1E1A17', skin: '#E8BD9D', tag: 'FM' },
    'BELCHONOKK': { bg1: '#2C3E50', bg2: '#131C26', ring: '#76A9FA', jersey: '#3B5998', hair: '#4A3320', skin: '#EDC6AA', tag: 'BL' },
    'Spinx':      { bg1: '#5C1B21', bg2: '#260B0E', ring: '#F2545E', jersey: '#C53030', hair: '#1B1614', skin: '#E0AF8D', tag: 'SP' },
    'PR':         { bg1: '#5B211E', bg2: '#260E0D', ring: '#F2C46D', jersey: '#B83227', hair: '#4F361E', skin: '#ECC4A6', tag: 'PR' },
    'torzsi':     { bg1: '#61251B', bg2: '#290F0B', ring: '#F6AD55', jersey: '#9B2C2C', hair: '#3A281A', skin: '#F0C9AC', tag: 'TZ' },
    'xertioN':    { bg1: '#571A24', bg2: '#240A0F', ring: '#FC8181', jersey: '#E53E3E', hair: '#221B17', skin: '#E4B898', tag: 'XR' },
    'xelex':      { bg1: '#4D2219', bg2: '#210E0A', ring: '#F2C46D', jersey: '#C05621', hair: '#2B211A', skin: '#E9C1A2', tag: 'XL' }
  };

  function playerAvatar(name, side = 'ct', size = 24, dead = false) {
    const p = PLAYERS[name] || {
      bg1: side === 'ct' ? '#1E3A5F' : '#5C221E',
      bg2: '#111318',
      ring: side === 'ct' ? '#6CB6FF' : '#F2C46D',
      jersey: side === 'ct' ? '#2B6CB0' : '#C53030',
      hair: '#241B16',
      skin: '#EBC2A4',
      tag: initials(name)
    };
    const gid = 'av-' + plain(name) + '-' + size;
    const svg = `<svg viewBox="0 0 40 40" fill="none" xmlns="http://www.w3.org/2000/svg">
      <defs>
        <linearGradient id="${gid}" x1="0" y1="0" x2="40" y2="40" gradientUnits="userSpaceOnUse">
          <stop stop-color="${p.bg1}"/><stop offset="1" stop-color="${p.bg2}"/>
        </linearGradient>
      </defs>
      <rect width="40" height="40" fill="url(#${gid})"/>
      <circle cx="32" cy="8" r="12" fill="${p.ring}" opacity="0.14"/>
      <path d="M7 40c1.2-7.5 6.4-11.5 13-11.5S31.8 32.5 33 40H7z" fill="${p.jersey}"/>
      <path d="M16 28.5h8l-4 5.5-4-5.5z" fill="#0D0F14" opacity="0.5"/>
      <rect x="17" y="23.5" width="6" height="5.5" rx="2.5" fill="${p.skin}"/>
      <circle cx="20" cy="17.5" r="7.2" fill="${p.skin}"/>
      <path d="M12.6 16.5c.3-4.6 3.5-7.4 7.4-7.4 4.1 0 7.1 2.7 7.4 7.4-1.4-2.1-3.8-3-7.4-3s-6 .9-7.4 3z" fill="${p.hair}"/>
      <path d="M11.8 16.2a8.4 8.4 0 0116.4 0" stroke="#181B22" stroke-width="2.2" stroke-linecap="round"/>
      <rect x="10.2" y="15.2" width="2.8" height="5.8" rx="1.4" fill="#222630" stroke="${p.ring}" stroke-width="0.7"/>
      <rect x="27" y="15.2" width="2.8" height="5.8" rx="1.4" fill="#222630" stroke="${p.ring}" stroke-width="0.7"/>
      <path d="M11.6 20.6c1.2 1.8 3.2 2.4 5.6 2.2" stroke="#181B22" stroke-width="1.1" stroke-linecap="round"/>
    </svg>`;
    return `<span class="steam-avatar ${side} ${dead ? 'dead' : ''}" style="width:${size}px;height:${size}px;" title="${name} (Steam avatar)">${svg}</span>`;
  }

  return { MAPS, TEAMS, PLAYERS, mapLogo, teamLogo, playerAvatar };
})();
