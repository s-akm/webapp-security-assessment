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

// 文字列に書いた正規表現をキーにした、道具の設定の表（経路ではない）
export const spacingRules = {
  '/^(margin|padding|gap)/': ['/(px|rem)$/'],
};
