-- Run against the mirrored database's Fabric SQL analytics endpoint.
SELECT Status, COUNT_BIG(*) AS OrderCount, SUM(Amount) AS TotalAmount,
       MAX(UpdatedUtc) AS LatestSourceUpdateUtc
FROM dbo.Orders
GROUP BY Status
ORDER BY Status;
