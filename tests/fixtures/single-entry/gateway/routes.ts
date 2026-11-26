import { listOrders, exportOrders, health, removeMember } from './handlers';
import { requireSession } from './session';

export const routes = {
  'GET /health': health,
  'GET /orders': requireSession(listOrders),
  'POST /orders/export': exportOrders,
  '/legacy': '/orders',
};

export const patterns = [
  [/^\/members\/(\d+)$/, removeMember],
  { pattern: /^\/reports\//, handler: requireSession(listOrders) },
];

export const menu = [
  { path: '/orders', label: '注文' },
  { path: '/members', label: 'メンバー' },
];
