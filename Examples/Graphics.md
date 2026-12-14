# Diagrams and equations

Use the expand icon at the top right of a graphic. Scroll to zoom, drag to pan, double-click to fit, and press **Esc** to return to the page.

## A rendering pipeline

```mermaid
flowchart LR
    A[Markdown] --> B{Block type}
    B -->|Diagram| C[Mermaid]
    B -->|Equation| D[SwiftMath]
    C --> E[Reader]
    D --> E
```

## The quadratic formula

For $ax^2+bx+c=0$ with $a\ne 0$, the solutions are:

$$
x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}
$$

## Below the surface

```mermaid
sequenceDiagram
    participant Reader
    participant Worker
    Reader->>Worker: Prepare diagram
    Worker-->>Reader: Return image and height
    Reader->>Reader: Restore scroll anchor
```

## A matrix inverse

```math
\begin{pmatrix}a & b \\ c & d\end{pmatrix}^{-1} = \frac{1}{ad-bc} \begin{pmatrix}d & -b \\ -c & a\end{pmatrix}
```

[Return to the top](#diagrams-and-equations)
