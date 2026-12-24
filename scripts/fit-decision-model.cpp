// Fits the logistic regression for train-decision-model.py, which compiles and runs this file.
//
// Input: "<features> <rows> <folds>", then per row "<fold> <good> <weight> <evidence...>" where the evidence is
// given as "index:value" and ends with "-1:0". Output: for every fold a model that never saw its rows, then one
// trained on all rows; each is a line with the bias, the weights and the weights of the products.

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <numeric>
#include <random>
#include <thread>
#include <utility>
#include <vector>

struct Row { int fold; float good, weight; std::vector<std::pair<int, float>> evidence; };

int main(int argc, char** argv) {
    const int epochs = atoi(argv[1]);
    const double l2 = atof(argv[2]), start = atof(argv[3]);
    int features, count, folds;
    if (scanf("%d %d %d", &features, &count, &folds) != 3) return 1;
    std::vector<Row> rows(count);
    for (Row& row : rows) {
        if (scanf("%d %f %f", &row.fold, &row.good, &row.weight) != 3) return 1;
        std::vector<std::pair<int, float>> single;
        for (int i; ;) {
            float v;
            if (scanf("%d:%f", &i, &v) != 2) return 1;
            if (i < 0) break;
            single.push_back({i, v});
        }
        row.evidence = single;
        // Products follow the values, row by row for i <= j.
        for (size_t a = 0; a < single.size(); a++) for (size_t b = a; b < single.size(); b++) {
            int i = single[a].first, j = single[b].first;
            row.evidence.push_back({features + i * features - i * (i - 1) / 2 + j - i, single[a].second * single[b].second});
        }
    }
    const int size = features + features * (features + 1) / 2;
    std::vector<std::vector<double>> models(folds + 1);
    std::vector<std::thread> pool;
    for (int fold = 0; fold <= folds; fold++) pool.emplace_back([&, fold] {
        std::vector<double> w(size + 1), squares(size + 1, 1e-3);
        std::vector<int> order;
        for (int i = 0; i < count; i++) if (rows[i].fold != fold) order.push_back(i);
        std::mt19937 random(fold);
        for (int epoch = 0; epoch < epochs; epoch++) {
            for (size_t i = order.size(); i > 1; i--) std::swap(order[i - 1], order[random() % i]);
            const double rate = start / (1 + epoch / 4.0);
            for (int index : order) {
                const Row& row = rows[index];
                double z = w[size];
                for (auto& [i, v] : row.evidence) z += w[i] * v;
                const double error = row.weight * (1 / (1 + std::exp(-z)) - row.good);
                squares[size] += error * error;
                w[size] -= rate * error / std::sqrt(squares[size]);
                for (auto& [i, v] : row.evidence) {
                    const double g = error * v + l2 * w[i];
                    squares[i] += g * g;
                    w[i] -= rate * g / std::sqrt(squares[i]);
                }
            }
        }
        models[fold] = w;
    });
    for (auto& thread : pool) thread.join();
    for (auto& w : models) {
        printf("%.6f", w[size]);
        for (int i = 0; i < size; i++) printf(" %.6f", w[i]);
        printf("\n");
    }
}
