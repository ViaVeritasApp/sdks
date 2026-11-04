# @viaveritas/react

React and React Native hooks for ViaVeritas features, on [`@viaveritas/sdk`](../sdk).

```sh
npm install @viaveritas/sdk @viaveritas/react
```

```tsx
import {Experiments, ViaVeritas} from '@viaveritas/sdk';
import {useFeature, useTrack, ViaVeritasProvider} from '@viaveritas/react';

const client = new ViaVeritas({key: 'vvpk_live_…'});
const experiments = new Experiments(client);

export function App() {
  return (
    <ViaVeritasProvider experiments={experiments}>
      <Checkout />
    </ViaVeritasProvider>
  );
}

function Checkout() {
  const label = useFeature('button-label', 'Buy');   // typed by the fallback, re-renders when it changes
  const track = useTrack();
  return <button onClick={() => track('purchase', {amount: 24.9})}>{label}</button>;
}
```

`useEvaluation(key)` says how a value was decided. For React Native, give the client its storage and lifecycle (see
`@viaveritas/sdk`).

MIT. Part of [ViaVeritas's SDKs](https://github.com/ViaVeritasApp/sdks).
