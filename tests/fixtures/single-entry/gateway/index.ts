import { routes, patterns } from './routes';
import { dispatch } from './dispatch';

export default {
  async fetch(request: Request, env: unknown): Promise<Response> {
    return dispatch(request, env, routes, patterns);
  },
};
