/* SAS 9.4 M9 OnDemand. Synthetic weighted GENMOD and LOGISTIC benchmarks. */
%put ODSVER=&sysvlong4;
data work.osll;
  input x y count n f w;
  datalines;
-2 2 0 10 2 2
-1 4 4 12 1 3
0 3 3 10 2 1
1 7 7 10 1 2
2 9 9 12 1 1
;
run;

%macro osllfit(t,d,y,opts=,fw=0);
proc genmod data=work.osll;
  %if &fw %then %do;
    freq f;
    weight w;
  %end;
  model &y=x / dist=&d &opts covb converge=1e-13;
  ods output ModelFit=work.osf&t CovB=work.osc&t;
run;
data _null_;
  set work.osf&t;
  put "FIT &t " criterion= value=best18.;
run;
data _null_;
  set work.osc&t;
  put "COV &t " (_numeric_) (=best18.);
run;
%mend;

%osllfit(n,normal,y,opts=link=identity scale=pearson)
%osllfit(g,gamma,y,opts=link=log scale=pearson)
%osllfit(i,igaussian,y,opts=link=log scale=pearson)
%osllfit(b,negbin,count,opts=link=log scale=0.5 noscale)
%osllfit(p,poisson,count,opts=link=log,fw=1)
%osllfit(l,binomial,y/n,opts=link=logit,fw=1)
%osllfit(wn,normal,y,opts=link=identity scale=pearson,fw=1)
%osllfit(wg,gamma,y,opts=link=log scale=pearson,fw=1)
%osllfit(wi,igaussian,y,opts=link=log scale=pearson,fw=1)
%osllfit(wb,negbin,count,opts=link=log scale=0.5 noscale,fw=1)
%osllfit(wp,poisson,count,opts=link=log scale=pearson,fw=1)
%osllfit(wl,binomial,y/n,opts=link=logit scale=pearson,fw=1)
%osllfit(mn,normal,y,opts=link=identity,fw=1)
%osllfit(mg,gamma,y,opts=link=log,fw=1)
%osllfit(mi,igaussian,y,opts=link=log,fw=1)

proc logistic data=work.osll;
  freq f;
  weight w;
  model y/n=x / converge=1e-12 covb;
  ods output FitStatistics=work.oslf;
run;
data _null_;
  set work.oslf;
  put 'LOGIT ' criterion= InterceptAndCovariates=best18.;
run;

proc logistic data=work.osll outmodel=work.osmodel;
  freq f;
  weight w;
  model y/n=x / converge=1e-12;
run;
data work.osnew;
  input x;
  datalines;
-1.5
0.25
3
.
;
run;
proc logistic inmodel=work.osmodel;
  score data=work.osnew out=work.osnewp;
run;
data _null_;
  set work.osnewp;
  put 'RESTORE ' (_numeric_) (=best18.);
run;
