import { Counter } from 'k6/metrics';
import w6TestOptimized from "./W6Test.js";
import w7TestOptimized from "./W7Test.js";


const w7Iteration = new Counter('w7Iteration');
const w6Iteration = new Counter('w6Iteration');




export const options = {
    setupTimeout: '2400s',
    scenarios: {
      w7_test: {
        executor: 'constant-arrival-rate',
        rate: 1,
        timeUnit: '3s',
        duration: '1800s', // 1 notifica ogni 3s per 30 minuti = 600 iterazioni totali = 200 per ciascuno dei 3 taxId
        preAllocatedVUs: 10,
        maxVUs: 50,
        tags: { test_type: 'analogicSoakTest' },
        exec: 'analogicSoakTest',
      },
      w6_test: {
        executor: 'constant-arrival-rate',
        rate: 1,
        timeUnit: '3s',
        duration: '1800s', // 1 notifica ogni 3s per 30 minuti = 600 iterazioni totali, stesso traffico di w7_test
        preAllocatedVUs: 10,
        maxVUs: 50,
        tags: { test_type: 'digitalSoakTest' },
        exec: 'digitalSoakTest',
      },
    }
  };



export function analogicSoakTest() {
    w7TestOptimized(true);
    w7Iteration.add(1);
}

export function digitalSoakTest() {
    w6TestOptimized(true);
    w6Iteration.add(1);
}
